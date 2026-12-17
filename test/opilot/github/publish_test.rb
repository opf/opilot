require_relative "../../test_helper"

module OPilot
  class PublishTest < Minitest::Test
    # Records what Publish asks the GitHub client to do, so we can assert the
    # branch goes to the fork and the PR is opened against the repo's upstream.
    class FakeGitHub
      attr_reader :forked, :pushed, :pr_calls, :gist_calls, :body_updates, :synced
      attr_accessor :sync_ok, :fork_result
      def initialize(existing: nil)
        @existing = existing; @forked = []; @pushed = []; @pr_calls = []; @gist_calls = []
        @body_updates = []; @synced = []; @sync_ok = true
      end
      def sync_fork_branch(fork, branch:); @synced << [fork, branch]; @sync_ok; end
      def login; "op-opilot"; end
      def ensure_fork(upstream); @forked << upstream; @fork_result || "me/#{upstream.split('/').last}"; end
      def find_open_pr(_base_repo, head:); @existing; end
      def push_branch(repo, branch:, worktree_path:); @pushed << [repo, branch]; end
      def create_gist(description:, files:, public: false)
        @gist_calls << { description: description, files: files, public: public }
        @gist_fails ? nil : "https://gist.github.com/me/abc"
      end
      attr_writer :gist_fails
      def create_draft_pr(repo, base:, head:, title:, body:, maintainer_can_modify: true)
        @pr_calls << { repo: repo, base: base, head: head, title: title, body: body, mcm: maintainer_can_modify }
        "https://github.com/#{repo}/pull/7"
      end
      def update_pr_body(repo, number, body); @body_updates << { repo: repo, number: number, body: body }; end
      attr_accessor :current_body, :current_title
      PrBody = Struct.new(:title, :body)
      def pull_request(_repo, _number) = PrBody.new(@current_title, @current_body)
      def title_updates = (@title_updates ||= [])
      def update_pr(repo, number, title: nil, body: nil)
        title_updates << title if title
        update_pr_body(repo, number, body) if body
      end
    end

    class FakeWorktree
      def rev_parse(_ref); "sha"; end          # branch "exists"
    end

    include TestFixtures

    def setup
      @tmpdir = Pathname(Dir.mktmpdir)
      @ctx    = build_ctx(@tmpdir, host: "test.host", contributor_token: "bot-tok")
      @repo   = @ctx.repos.default
      state   = @ctx.state_dir

      @dir = state / "work_packages" / "test.host" / "42"
      (@dir / "repos" / @repo.name).mkpath
      (@dir / "repos" / @repo.name / "pr.md").write("# Ticket\nhttps://test.host/work_packages/42\n\nPR body here")

      @publish = build_publish
      @github  = @publish.instance_variable_get(:@github)
    end

    def build_publish
      publish = GitHub::Publish.new(@ctx)
      publish.instance_variable_set(:@github, FakeGitHub.new)
      publish.instance_variable_set(:@worktrees, { @repo.name => FakeWorktree.new })
      publish
    end

    def pr_url_file
      @dir / "repos" / @repo.name / "pr_url.txt"
    end

    def test_pushes_to_fork_and_opens_pr_against_upstream
      url = nil
      capture_io { url = @publish.open_pr("42", "Fix the bug", "bug/42-fix-the-bug", @repo) }

      assert_equal ["opf/openproject"], @github.forked
      assert_equal [["me/openproject", "bug/42-fix-the-bug"]], @github.pushed,
                   "the branch must be pushed to the fork, never to upstream"
      call = @github.pr_calls.first
      assert_equal "opf/openproject", call[:repo], "the PR is opened against the repo's upstream"
      assert_equal "dev", call[:base], "base comes from the repo, not a hardcoded dev"
      assert_equal "me:bug/42-fix-the-bug", call[:head], "cross-repo head is fork_owner:branch"
      assert_equal true, call[:mcm], "fork PRs allow maintainer edits"
      assert_equal "https://github.com/opf/openproject/pull/7", url
      assert_equal url, pr_url_file.read
    end

    def test_fork_pr_gets_the_adopt_note_with_its_real_number
      capture_io { @publish.open_pr("42", "Fix the bug", "bug/42-fix-the-bug", @repo) }

      refute_includes @github.pr_calls.first[:body], "opilot-adopt",
                      "the note needs the PR number, which doesn't exist at create time"
      update = @github.body_updates.first
      refute_nil update, "the body is patched right after creation"
      assert_equal "opf/openproject", update[:repo]
      assert_equal 7, update[:number]
      assert_includes update[:body],
                      "`opilot-adopt 7` ([setup guide](https://github.com/opf/opilot#adopting-an-opilot-pr))",
                      "the note links the setup doc and names this PR's concrete number"
      # It reads as the banner's second bullet, directly under the first — not
      # buried after the description.
      assert_match(/^\* To ask for a change, write a comment to @\S+ .*\n\* To ship the PR, first make it yours: run `opilot-adopt 7`/,
                   update[:body], "the note is the banner's second bullet")
      assert_includes update[:body], "* To check out the branch: `gh pr checkout 7`.",
                      "the note names the checkout command with this PR's number"
      assert_includes update[:body], "PR body here", "the rest of the description is untouched"
    end

    def test_banner_is_collapsed_with_the_disclaimer_as_summary
      capture_io { @publish.open_pr("42", "Fix the bug", "bug/42-fix-the-bug", @repo) }

      body = @github.body_updates.first[:body]
      assert_match(%r{\A<!-- opilot:banner -->\n<details>\n<summary>🤖 This is an AI-generated prototype\.</summary>\n\n\* },
                   body, "the disclaimer is the summary, with a blank line before the list")
      assert_match(%r{gh pr checkout 7`\.\n\n</details>\n<!-- /opilot:banner -->}, body,
                   "<details> closes after a blank line, inside the fence")
    end

    # The fence is what `opilot-adopt` deletes, so both the disclaimer and the adopt
    # note must fall inside it — a note left outside would survive adoption and
    # tell a maintainer to adopt their own PR.
    def test_bot_preamble_is_fenced_for_opilot_adopt
      capture_io { @publish.open_pr("42", "Fix the bug", "bug/42-fix-the-bug", @repo) }

      body = @github.body_updates.first[:body]
      fenced = body[/#{Regexp.escape(GitHub::Publish::BANNER_OPEN)}\n(.*?)\n#{Regexp.escape(GitHub::Publish::BANNER_CLOSE)}/m, 1]
      refute_nil fenced, "the preamble is wrapped in the fence the adopt script deletes"
      assert_includes fenced, "AI-generated prototype"
      assert_includes fenced, "opilot-adopt 7"
      assert body.start_with?(GitHub::Publish::BANNER_OPEN), "the fence opens the body"

      # What `opilot-adopt` is left with once it deletes the range.
      rest = body.sub(/#{Regexp.escape(GitHub::Publish::BANNER_OPEN)}.*?#{Regexp.escape(GitHub::Publish::BANNER_CLOSE)}\n/m, "")
      refute_includes rest, "AI-generated prototype", "the disclaimer does not survive adoption"
      refute_includes rest, "opilot-adopt", "the adopt note does not survive adoption"
      assert_includes rest, "PR body here", "the description does"
    end

    def test_pr_body_defangs_the_wp_link
      capture_io { @publish.open_pr("42", "Fix the bug", "bug/42-fix-the-bug", @repo) }

      body = @github.pr_calls.first[:body]
      assert_includes body, "hxxps://test.host/work_packages/42",
                      "the WP link's scheme is defanged so OpenProject won't auto-reference the WP"
      refute_includes body, "https://test.host/work_packages/42",
                      "the live (linkable) scheme must not survive in a contributor PR"
    end

    def test_base_branch_comes_from_the_repo
      ck = Registry.build(
        script_dir: @tmpdir, state_dir: @ctx.state_dir,
        config_path: write_repos("repos" => [{ "name" => "ck", "upstream" => "opf/commonmark-ckeditor-build", "base" => "main" }])
      )["ck"]
      (@dir / "repos" / "ck").mkpath
      (@dir / "repos" / "ck" / "pr.md").write("body")
      @publish.instance_variable_set(:@worktrees, { "ck" => FakeWorktree.new })

      capture_io { @publish.open_pr("42", "Fix", "bug/42-fix", ck) }
      assert_equal "main", @github.pr_calls.first[:base]
      assert_equal "opf/commonmark-ckeditor-build", @github.pr_calls.first[:repo]
    end

    def test_uses_the_per_wp_base_override_when_present
      (@dir / "target_base.json").write(JSON.generate("openproject" => "release/17.6"))

      capture_io { @publish.open_pr("42", "Fix the bug", "bug/42-fix-the-bug", @repo) }

      assert_equal "release/17.6", @github.pr_calls.first[:base],
                   "the PR targets the per-WP base override, not the repo default"
    end

    # The backstop on the one publishing shape opilot has: if the fork lookup
    # ever resolves to the canonical repo itself (a bot account that turns out to
    # own the upstream), the push is refused instead of landing on opf/*.
    def test_the_pr_takes_the_title_written_at_commit_time
      (@dir / "repos" / @repo.name / "pr_title.txt").write("Show a toast after copying a link\n")
      capture_io { @publish.open_pr("42", "OPilot showcase: try the commands", "bug/42-x", @repo) }
      assert_equal "[#42] Show a toast after copying a link", @github.pr_calls.last[:title]
    end

    def test_a_branch_committed_before_titles_keeps_the_subject
      capture_io { @publish.open_pr("42", "Fix the bug", "bug/42-x", @repo) }
      assert_equal "[#42] Fix the bug", @github.pr_calls.last[:title]
    end

    def test_a_canonical_push_target_is_refused_and_opens_no_pr
      @github.fork_result = "opf/openproject"
      url = :unset
      out, = capture_io { url = @publish.open_pr("42", "Fix the bug", "bug/42-fix-the-bug", @repo) }

      assert_nil url
      assert_empty @github.pushed, "opilot must never push to a canonical repo"
      assert_empty @github.pr_calls, "no push → no PR"
      refute pr_url_file.exist?
      assert_includes out, "Refusing to push"
    end

    def test_missing_token_opens_no_pr
      @ctx.contributor_token = nil
      out, = capture_io { @publish.open_pr("42", "Fix the bug", "bug/42-fix-the-bug", @repo) }
      assert_includes out, "GITHUB_CONTRIBUTOR_TOKEN is not set"
      assert_empty @github.pushed
    end

    def test_existing_pr_is_reported_without_pushing
      @publish.instance_variable_set(:@github, FakeGitHub.new(existing: "https://github.com/opf/openproject/pull/3"))

      capture_io { @publish.open_pr("42", "Fix the bug", "bug/42-fix-the-bug", @repo) }

      github = @publish.instance_variable_get(:@github)
      assert_empty github.pushed, "an already-open PR must not be re-pushed"
      assert_empty github.pr_calls
      assert_equal "https://github.com/opf/openproject/pull/3", pr_url_file.read
    end

    def test_plan_is_uploaded_as_a_secret_gist_and_linked_from_the_pr
      (@dir / "plan.md").write("## Plan\nDo the thing.")

      capture_io { @publish.open_pr("42", "Fix the bug", "bug/42-fix-the-bug", @repo) }

      gist = @github.gist_calls.first
      refute_nil gist, "the plan should be uploaded as a gist"
      assert_equal false, gist[:public], "the plan gist must be secret"
      assert_equal ["wp-42-plan.md"], gist[:files].keys
      assert_includes gist[:files]["wp-42-plan.md"], "Do the thing."

      body = @github.pr_calls.first[:body]
      assert_includes body, "📋 **Implementation plan:** https://gist.github.com/me/abc"
      assert_includes body, "PR body here", "the per-repo PR description is still present"

      assert_equal "https://gist.github.com/me/abc",
                   (@dir / "gist_url.txt").read.strip, "the gist URL is cached for reuse"
    end

    def test_no_plan_means_no_gist_and_no_plan_link
      capture_io { @publish.open_pr("42", "Fix the bug", "bug/42-fix-the-bug", @repo) }

      assert_empty @github.gist_calls, "with no plan.md there is nothing to gist"
      refute_includes @github.pr_calls.first[:body], "Implementation plan:"
    end

    def test_cached_gist_url_is_reused_without_a_second_upload
      (@dir / "plan.md").write("## Plan")
      (@dir / "gist_url.txt").write("https://gist.github.com/me/cached\n")

      capture_io { @publish.open_pr("42", "Fix the bug", "bug/42-fix-the-bug", @repo) }

      assert_empty @github.gist_calls, "a cached gist URL must not trigger a new upload"
      assert_includes @github.pr_calls.first[:body],
                      "📋 **Implementation plan:** https://gist.github.com/me/cached"
    end

    # --- chat artifacts ---------------------------------------------------

    def test_artifacts_are_published_as_one_secret_gist
      url = @publish.artifact_gist("42", "Fix the bug",
                                   { "flow.md" => "```mermaid\ngraph TD;\n```", "notes.md" => "hi" })

      assert_equal "https://gist.github.com/me/abc", url
      gist = @github.gist_calls.first
      assert_equal false, gist[:public], "an artifact gist must be secret"
      assert_equal %w[flow.md notes.md], gist[:files].keys, "every artifact rides in ONE gist"
      assert_includes gist[:description], "opilot artifact: #42 — Fix the bug"
    end

    def test_artifacts_need_a_publishing_identity
      @ctx.contributor_token = nil
      out, = capture_io { assert_nil build_publish.artifact_gist("42", "S", { "a.md" => "x" }) }

      assert_includes out, "GITHUB_CONTRIBUTOR_TOKEN is not set"
    end

    def test_a_failed_artifact_gist_returns_nil
      @github.gist_fails = true

      assert_nil @publish.artifact_gist("42", "Fix the bug", { "a.md" => "x" })
    end

    def test_no_artifacts_means_no_gist
      assert_nil @publish.artifact_gist("42", "Fix the bug", {})
      assert_empty @github.gist_calls
    end

    # --- the pd spec PR (opened inside the bot's own fork) ----------------

    def spec_state(change_id = "add-x")
      store = PD::ChangeStore.new(@ctx, @repo)
      dir   = (@tmpdir / "changes" / change_id).tap(&:mkpath)
      PD::ChangeState.new(change_id: change_id, store: store, state_dir: dir)
    end

    def test_the_spec_pr_is_opened_inside_the_fork_on_both_sides
      state = spec_state
      url = capture_io { @publish.open_spec_pr(state, @repo, body: "why") }.then { state.pr_url_file.read.strip }

      call = @github.pr_calls.first
      assert_equal "me/openproject", call[:repo], "the PR lives in the fork, not on opf/*"
      assert_equal @repo.base, call[:base]
      assert_equal "spec/add-x", call[:head]
      assert_equal false, call[:mcm], "GitHub 422s a same-repo PR with maintainer edits on"
      assert_equal [["me/openproject", "spec/add-x"]], @github.pushed
      assert_equal "https://github.com/me/openproject/pull/7", url
    end

    def test_the_forks_base_is_levelled_with_upstream_before_the_pr_is_opened
      # The spec branch is cut from the clone, which tracks UPSTREAM; the PR's
      # base is the fork's copy of that branch, frozen at fork-creation time.
      # Left stale, the diff carries every intervening upstream commit and the
      # PR is unreviewable.
      capture_io { @publish.open_spec_pr(spec_state, @repo, body: "why") }
      assert_equal [["me/openproject", @repo.base]], @github.synced
    end

    def test_a_fork_that_cannot_be_synced_still_gets_its_pr
      # A diverged fork can't be fast-forwarded. A noisy PR beats no PR.
      @github.sync_ok = false
      capture_io { @publish.open_spec_pr(spec_state, @repo, body: "why") }
      assert_equal 1, @github.pr_calls.length
    end

    def test_an_existing_spec_pr_is_reused_rather_than_reopened
      github = FakeGitHub.new(existing: "https://github.com/me/openproject/pull/3")
      publish = GitHub::Publish.new(@ctx)
      publish.instance_variable_set(:@github, github)
      state = spec_state

      assert_equal "https://github.com/me/openproject/pull/3",
                   capture_io { publish.open_spec_pr(state, @repo, body: "why") }.then { state.pr_url_file.read.strip }
      assert_empty github.pr_calls
      assert_empty github.pushed, "an open PR means the branch is already there"
    end

    BODY = "<!-- opilot:banner -->\n🤖 This is an AI-generated prototype.\n<!-- /opilot:banner -->\n\n" \
           "📋 **Implementation plan:** https://gist.github.com/me/abc\n\n# Ticket\n\nold text\n"

    def describe(reply, body: BODY, title: "[TTP2-21] Old title")
      @gh = FakeGitHub.new
      @gh.current_body = body
      @gh.current_title = title
      rest = GitHub::Publish.new(@ctx, github: @gh).apply_pr_edits("opf/openproject", 7, reply)
      [rest, @gh.body_updates]
    end

    def test_a_description_block_replaces_the_text_below_the_banner_and_plan_link
      rest, updates = describe("BEGIN DESCRIPTION\n# Ticket\n\nnew text\nEND DESCRIPTION\nREPLY:\nDone.")
      body = updates.first[:body]
      assert body.start_with?("<!-- opilot:banner -->"), "the banner stays first"
      assert_includes body, "📋 **Implementation plan:** https://gist.github.com/me/abc\n\n# Ticket\n\nnew text"
      refute_includes body, "old text"
      assert_equal "Done.", Helpers.extract_reply(rest)
    end

    def test_a_copied_banner_is_not_duplicated
      _, updates = describe("BEGIN DESCRIPTION\n#{BODY}\nEND DESCRIPTION\nREPLY:\nDone.")
      assert_equal 1, updates.first[:body].scan("<!-- opilot:banner -->").length,
                   "one banner, the kept one"
      assert_equal 1, updates.first[:body].scan("Implementation plan").length
    end

    def test_the_legacy_chomper_fence_is_kept_too
      legacy = BODY.gsub("opilot:banner", "chomper:banner")
      _, updates = describe("BEGIN DESCRIPTION\nnew\nEND DESCRIPTION\nREPLY:\nDone.", body: legacy)
      assert updates.first[:body].start_with?("<!-- chomper:banner -->")
      assert updates.first[:body].end_with?("\n\nnew\n")
    end

    def test_a_body_without_a_banner_is_never_replaced_and_the_reply_says_so
      rest, updates = describe("BEGIN DESCRIPTION\nnew\nEND DESCRIPTION\nREPLY:\nDone.", body: "# Ticket\n\nhuman text")
      assert_empty updates
      assert_match(/did not change the PR description: it has no opilot banner/, rest)
    end

    def test_a_cut_off_block_changes_nothing_and_the_reply_says_so
      rest, updates = describe("REPLY:\nDone.\nBEGIN DESCRIPTION\nhalf")
      assert_empty updates
      assert_match(/cut off/, rest)
    end

    def test_a_title_line_keeps_the_current_label
      rest, updates = describe("TITLE: Cascade the semantic alias foreign key\nREPLY:\nRenamed it.")
      assert_equal ["[TTP2-21] Cascade the semantic alias foreign key"], @gh.title_updates
      assert_empty updates, "a title-only request leaves the body alone"
      assert_equal "Renamed it.", Helpers.extract_reply(rest)
    end

    def test_a_title_with_its_own_label_does_not_get_two
      describe("TITLE: [TTP2-21] New title\nREPLY:\nok")
      assert_equal ["[TTP2-21] New title"], @gh.title_updates
    end

    def test_a_title_and_a_description_go_in_one_edit
      describe("TITLE: New title\nBEGIN DESCRIPTION\nnew\nEND DESCRIPTION\nREPLY:\nok")
      assert_equal ["[TTP2-21] New title"], @gh.title_updates
      assert_equal 1, @gh.body_updates.length
    end

    def test_a_title_line_after_the_reply_marker_is_reply_text
      rest, = describe("REPLY:\nTITLE: is a word I used")
      assert_empty @gh.title_updates
      assert_includes rest, "TITLE: is a word I used"
    end

    def test_a_reply_without_a_block_reads_and_writes_nothing
      rest, updates = describe("REPLY:\nJust an answer.")
      assert_empty updates
      assert_equal "REPLY:\nJust an answer.", rest
    end

    private

    def write_repos(doc)
      path = @tmpdir / "repos2.json"
      path.write(JSON.generate(doc))
      path
    end
  end
end
