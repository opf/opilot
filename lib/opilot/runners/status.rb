require "rainbow"

module OPilot
  module Runners
    # `./opilot status` — the work packages opilot has acted on (read from
    # .opilot/), then what the token may do in each OpenProject project. The
    # second part reads the API; a failure there is reported, never fatal.
    class Status
      Resource = Clients::OpenProject::Resource
      Query    = Clients::OpenProject::Query

      # "May comment" has no capability action, so it is read from one work
      # package per project. The reads run COMMENT_CHECK_THREADS at a time; past
      # MAX_COMMENT_CHECKS projects the rest are shown unchecked.
      MAX_COMMENT_CHECKS    = 200
      COMMENT_CHECK_THREADS = 8

      def initialize(ctx, api: nil)
        @ctx = ctx
        @api = api
      end

      def run
        work_packages
        access
      end

      private

      def work_packages
        items_dir = Helpers.items_dir(@ctx)
        dirs = items_dir.exist? ? items_dir.children.select(&:directory?).sort : []

        rows = dirs.filter_map do |dir|
          # Per-repo PR urls live under <id>/repos/<name>/pr_url.txt — a WP may
          # have shipped to several repos.
          pr_files = (dir / "repos").exist? ? (dir / "repos").children.map { |d| d / "pr_url.txt" }.select(&:exist?) : []
          # Only work packages opilot has acted on — not every polled (cached) WP.
          # options.json counts: opilot answered with implementation options and is
          # waiting for a number, which is action taken and work still open.
          next unless (dir / "plan.md").exist? || (dir / "options.json").exist? || pr_files.any?
          item = Helpers.safe_json_read(dir / "item.json") || {}
          {
            id:       dir.basename.to_s,
            subject:  item["subject"] || "(unknown)",
            url:      item["url"],
            pr_urls:  pr_files.map { |f| f.read.strip },
            awaiting: !(dir / "plan.md").exist? && pr_files.empty? && (dir / "options.json").exist?
          }
        end

        if rows.empty?
          puts ""
          puts "  Nothing yet. Run ./opilot agent and mention @opilot on a work package."
          puts ""
          return
        end

        shipped  = rows.count { |r| r[:pr_urls].any? }
        awaiting = rows.count { |r| r[:awaiting] }
        planned  = rows.length - shipped - awaiting
        puts ""
        puts "  📝 #{planned} planned   ⏳ #{awaiting} awaiting a choice   🚀 #{shipped} shipped"
        puts ""
        rows.each do |r|
          flag = if r[:pr_urls].any? then "🚀" elsif r[:awaiting] then "⏳" else "📝" end
          puts "    #{flag} #{Rainbow(Helpers.wp_label(r[:id]).ljust(7)).bold}  #{Rainbow(r[:subject]).bold}"
          puts "               #{r[:url]}" if r[:url]
          r[:pr_urls].each { |u| puts "               PR: #{u}" }
        end
        puts ""
      end

      def access
        unless @ctx.op_url && @ctx.token
          puts "  OpenProject access: not checked — OPENPROJECT_URL and OPENPROJECT_TOKEN are not set."
          puts ""
          return
        end
        api = @api ||= Clients::OpenProject::Client.new(@ctx.op_url, @ctx.token)
        me = api.me.value!
        projects = all(:projects) { |page, size| api.projects(page: page, page_size: size) }
        roles = project_roles(api)

        puts Rainbow("  OpenProject access — #{@ctx.op_url} as #{me["name"]} (user #{me["id"]})").bold
        puts "    #{projects.length} project(s) visible"
        return puts("") if projects.empty?

        comments = comment_checks(api, projects.first(MAX_COMMENT_CHECKS).map { |p| p["id"] })
        rows = projects.each_with_index.map do |project, i|
          [label(project), roles[project["id"].to_s] || "not a member", comments[i] || "–",
           Resource.create_wp_allowed?(project) ? "yes" : "no"]
        end
        table([["Project", "Role", "Comment", "Create WP"]] + rows)
        puts ""
        puts "    Comment: opilot can answer @opilot there. Create WP: `create wp`, `pd` and"
        puts "    `appsignal fix` can create work packages there. ? = no work package to check."
        if projects.length > MAX_COMMENT_CHECKS
          puts "    – = not checked: only the first #{MAX_COMMENT_CHECKS} projects are checked for comments."
        end
        puts ""
      rescue Clients::OpenProject::Error => e
        puts "  OpenProject access: could not read it (#{e.message})."
        puts ""
      end

      # Every element of a collection; a failed page raises the typed error.
      def all(what)
        code, elements, = Clients::OpenProject::Lookup.new(@api).all_pages { |page, size| yield(page, size) }
        raise Clients::OpenProject::Error.new("reading #{what} answered HTTP #{code}", code: code) unless elements
        elements
      end

      # { project id => "Role, Role" } from the token's own memberships. A failed
      # read shows "?" for every project rather than a wrong "not a member".
      def project_roles(api)
        all(:memberships) do |page, size|
          api.memberships(filters_json: Query.filter("principal", "=", "me"), page: page, page_size: size)
        end.to_h do |m|
          [Resource.link_id(m, "project").to_s, Array(m.dig("_links", "roles")).map { |r| r["title"] }.join(", ")]
        end
      rescue Clients::OpenProject::Error
        Hash.new("?")
      end

      # may_comment for each id, in order, on a small pool of threads. The client
      # keeps no state between requests, so the threads share it.
      def comment_checks(api, ids)
        queue = Queue.new
        ids.each_with_index { |id, i| queue << [i, id] }
        queue.close
        results = Array.new(ids.length)
        Array.new([COMMENT_CHECK_THREADS, ids.length].min) do
          Thread.new do
            while (job = queue.pop)
              results[job[0]] = may_comment(api, job[1])
            end
          end
        end.each(&:join)
        results
      end

      # The addComment link on one of the project's own work packages. A failed
      # read is "?", so one bad project never hides the others.
      def may_comment(api, project_id)
        res = api.work_packages(filters_json: Query.filter("project", "=", project_id), page_size: 1,
                                include_subprojects: false)
        return "?" unless res.code == 200
        wp = Resource.elements(res.body).first
        return "?" unless wp
        wp.dig("_links", "addComment") ? "yes" : "no"
      rescue Clients::OpenProject::Error
        "?"
      end

      def label(project)
        name = project["name"].to_s
        name = "#{name[0, 27]}…" if name.length > 28
        "#{project["identifier"]}  #{name}"
      end

      def table(rows)
        widths = rows.transpose.map { |col| col.map { |c| c.to_s.length }.max }
        rows.each_with_index do |row, i|
          line = "    " + row.each_with_index.map { |c, j| c.to_s.ljust(widths[j]) }.join("  ").rstrip
          puts(i.zero? ? Rainbow(line).bold : line)
        end
      end
    end
  end
end
