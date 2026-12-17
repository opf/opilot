require "octokit"
require "faraday"
require "retriable"
require "open-uri"
require "uri"

module OPilot
  module Clients
    # GitHub API client. All GitHub interactions live here — REST calls via
    # Octokit and branch pushes via git; callers never touch Octokit or
    # construct GitHub URLs directly.
    class GitHub
      # Transient failures worth a retry on idempotent (GET) calls: a dropped,
      # refused, or timed-out connection — Octokit/Faraday wrap the underlying
      # EOFError/Errno as these — plus GitHub's own 5xx and rate-limit
      # responses. A 4xx (Octokit::ClientError) is a real answer, not a blip, so
      # it is deliberately excluded. Mirrors Clients::HTTP's policy for the
      # Net::HTTP path; note faraday-retry's own defaults do NOT include
      # Faraday::ConnectionFailed, which is exactly the "end of file reached"
      # case that otherwise crashes a long-running poll.
      RETRYABLE = [
        Faraday::ConnectionFailed, Faraday::TimeoutError, Faraday::SSLError,
        Octokit::ServerError, Octokit::TooManyRequests
      ].freeze

      # A GraphQL answer with no data, or not in the shape asked for.
      class GraphQLError < StandardError; end

      # Retry tuning, overridable so the test suite can disable real sleeps
      # (see test/test_helper.rb), exactly as Clients::HTTP does.
      @max_tries     = 3
      @base_interval = 2
      class << self
        attr_accessor :max_tries, :base_interval
      end
      # Branches the runner must never push to, regardless of what a work
      # package's type/title produces. These are the base/deploy branches across
      # every product repo opilot targets (`dev` for openproject, `main`/`master`
      # for the satellite repos) plus `release*`. A fix branch always looks like
      # `bug/<id>-<slug>`, so a push to one of these can only be a bug or a crafted
      # WP and is refused outright — a static superset of the registry's bases, so
      # the guard needs no registry to stay correct.
      PROTECTED_BRANCHES = %w[dev main master].freeze

      def self.protected_branch?(branch)
        PROTECTED_BRANCHES.include?(branch) || branch.start_with?("release")
      end

      # Logs every API request (RequestLog).
      class LogRequests < Faraday::Middleware
        def call(env)
          RequestLog.log("GitHub #{env.method.upcase} #{env.url.path.delete_prefix("/")}")
          @app.call(env)
        end
      end

      def initialize(token)
        @token   = token
        middleware = Octokit::Default::MIDDLEWARE.dup.tap { |stack| stack.insert(0, LogRequests) }
        @octokit = Octokit::Client.new(access_token: token, middleware: middleware)
      end

      # Run an idempotent Octokit call, retrying transient network/5xx/rate-limit
      # failures a few times before giving up. Only safe to wrap GETs: a retried
      # POST could double-create a comment or PR if the first attempt actually
      # landed before the connection dropped, so writes are left to fail and be
      # handled by the caller's loop guard.
      def with_retry
        Retriable.retriable(
          on: RETRYABLE, tries: self.class.max_tries,
          base_interval: self.class.base_interval, multiplier: 2.0,
          on_retry: proc { |e, try, _, next_interval|
            wait = next_interval ? " — retrying in #{next_interval.round}s…" : ""
            warn "  ⚠ GitHub #{e.class} (attempt #{try})#{wait}"
          }
        ) { yield }
      end

      # Run a block with Octokit auto-pagination on, restoring it afterwards.
      # Octokit defaults auto_paginate to false, so list endpoints return only the
      # first page; CI calls must see every page to read a commit's full status.
      # Scoped per-call so other callers keep the cheaper single-page behaviour.
      def paginated
        prev = @octokit.auto_paginate
        @octokit.auto_paginate = true
        yield
      ensure
        @octokit.auto_paginate = prev
      end

      # Ensure the authenticated account's fork of `upstream` ("owner/repo")
      # exists and return its full name ("me/repo"). Idempotent: GitHub returns
      # the existing fork if one is already present, otherwise creates it.
      # opilot pushes branches to this fork and opens the PR against upstream,
      # so the token never needs write access to upstream itself.
      #
      # Forking is asynchronous: on first creation the repo may not be pushable
      # for a moment, so we wait until the API reports it exists before returning.
      def ensure_fork(upstream)
        full_name = @octokit.fork(upstream).full_name
        10.times do
          break if @octokit.repository?(full_name)
          sleep 1
        end
        full_name
      end

      # Fast-forward a fork's branch to its upstream — the API behind GitHub's
      # "Sync fork" button (no Octokit helper, hence the raw POST). Returns true
      # when the fork is (now) level.
      #
      # A fork's branch is frozen at fork-creation time while opilot's clones
      # track upstream, so without this a PR opened inside the fork shows every
      # intervening upstream commit as if the change had made them. Non-fatal: a
      # genuinely diverged branch 409s and the caller carries on, since a noisy PR
      # beats no PR.
      def sync_fork_branch(fork, branch:)
        with_retry { @octokit.post("/repos/#{fork}/merge-upstream", branch: branch) }
        true
      rescue Octokit::Error => e
        warn "  ⚠ Could not sync #{fork}'s #{branch} with upstream (#{e.class}) — " \
             "the PR diff may include unrelated upstream commits."
        false
      end

      # The bot account's git identity, as [name, email], for authoring commits.
      # Uses GitHub's no-reply email (`<id>+<login>@users.noreply.github.com`) so
      # commits attribute to the bot account and the operator's address is never
      # exposed on a public PR.
      def author_identity
        u = with_retry { @octokit.user }
        ["#{u.name || u.login}", "#{u.id}+#{u.login}@users.noreply.github.com"]
      end

      # The authenticated account's login (the bot's username), memoized — used
      # to recognise an @-mention of the bot itself as a trigger.
      def login
        @login ||= with_retry { @octokit.user }.login
      end

      # The classic-PAT scopes this token carries, from the X-OAuth-Scopes header
      # on a /user call. Empty for a fine-grained token (which has no such
      # header) and empty on failure — so callers must treat empty as "unknown",
      # never as "no permissions".
      def token_scopes
        with_retry { @octokit.scopes }
      rescue StandardError
        []
      end

      # Pushes a local branch to GitHub. Authenticates via a credential helper
      # so the token never appears in argv (visible via ps/proc).
      def push_branch(repo, branch:, worktree_path:)
        if self.class.protected_branch?(branch)
          raise "Refusing to push to protected branch #{branch.inspect}"
        end

        git_over_https(repo, worktree_path, "push", "#{branch}:#{branch}") \
          or raise "git push failed for branch #{branch}"
      end

      # Fetches a branch's current head from GitHub into FETCH_HEAD, over HTTPS
      # with the credential helper — never the worktree's `origin`, which may be
      # an SSH remote (git@github.com:…) with no key/known_hosts in the
      # container, dropping git into an interactive host-key prompt. Read-only,
      # so unlike push_branch it needs no protected-branch guard.
      def fetch_branch(repo, branch:, worktree_path:)
        git_over_https(repo, worktree_path, "fetch", "--no-tags", branch) \
          or raise "git fetch failed for branch #{branch}"
      end

      # Run one git command against `repo`'s HTTPS URL from `worktree_path`,
      # authenticated by a credential helper so the token never appears in argv
      # (visible via ps/proc). `args` is the subcommand and its flags; the remote
      # URL is appended after them, before any refspec passed last.
      #
      # One copy, because this is where the token is handled — a change to the
      # helper string or the `-c` pair must reach both push and fetch.
      CRED_HELPER = '!f() { echo username=x-access-token; echo "password=$OPILOT_GH_TOKEN"; }; f'.freeze

      def git_over_https(repo, worktree_path, subcommand, *args)
        refspec = args.pop
        RequestLog.log("git #{subcommand} #{repo} #{refspec}")
        system(
          { "OPILOT_GH_TOKEN" => @token },
          "git", "-C", worktree_path.to_s,
          "-c", "credential.helper=",           # clear any inherited helpers
          "-c", "credential.helper=#{CRED_HELPER}",
          subcommand, *args, "https://github.com/#{repo}.git", refspec
        )
      end

      # Returns the URL of an open PR on `base_repo` whose head is `head`
      # ("fork_owner:branch" for a cross-repo fork PR), or nil.
      def find_open_pr(base_repo, head:)
        prs = with_retry { @octokit.pull_requests(base_repo, head: head, state: "open") }
        prs.first&.html_url
      rescue Octokit::Error, Faraday::Error
        nil
      end

      # Create a gist and return its html_url, or nil on failure (e.g. the token
      # lacks the `gist` scope). Secret by default: unlisted and unindexed, but
      # readable by anyone with the link.
      #
      # `files` is {name => content}; the Octokit wrapper shape is applied here so
      # no caller repeats it. Several files make one gist — a chat answer's
      # artifacts belong together.
      def create_gist(description:, files:, public: false)
        payload = files.to_h { |name, content| [name, { content: content }] }
        @octokit.create_gist(description: description, public: public, files: payload).html_url
      rescue Octokit::Error, Faraday::Error => e
        warn "  Warning: could not create gist (#{description}): #{e.message}"
        nil
      end

      # Creates a draft PR and returns its URL. `maintainer_can_modify` lets
      # anyone with push access to the base repo push to the PR's branch in the
      # fork ("Allow edits by maintainers") — so opf maintainers can take the PR
      # over. Only works because the fork is a personal (user) account, and must
      # be false for a same-repo (direct-mode) PR: GitHub rejects the flag with a
      # 422 when head and base live in the same repository.
      def create_draft_pr(repo, base:, head:, title:, body:, maintainer_can_modify: true)
        pr = @octokit.create_pull_request(
          repo, base, head, title, body, draft: true, maintainer_can_modify: maintainer_can_modify
        )
        pr.html_url
      end

      # Fetch a pull request's metadata (used for the head branch and title).
      def pull_request(repo, number)
        with_retry { @octokit.pull_request(repo, number) }
      end

      # Every open PR the token's own account authored, from one GraphQL query
      # (forks included, no search-index lag). gh-agent compares `updated_at`
      # with its pr.json and spends a REST call only on a PR that changed.
      OPEN_PRS_QUERY = <<~GQL.freeze
        query($cursor: String) {
          viewer {
            pullRequests(states: OPEN, first: 100, after: $cursor) {
              pageInfo { hasNextPage endCursor }
              nodes {
                url updatedAt headRefOid headRefName title body
                headRepository { nameWithOwner }
                commits(last: 1) { nodes { commit { statusCheckRollup { contexts(first: 1) {
                  checkRunCountsByState { state count }
                  statusContextCountsByState { state count }
                } } } } }
              }
            }
          }
        }
      GQL
      OPEN_PRS_MAX_PAGES = 10

      # Check-run and status states that mean "failed" and "not done yet".
      CI_FAILED_STATES  = %w[FAILURE TIMED_OUT ACTION_REQUIRED STARTUP_FAILURE ERROR].freeze
      CI_RUNNING_STATES = %w[IN_PROGRESS QUEUED PENDING WAITING REQUESTED EXPECTED].freeze

      # [{"url", "updated_at", "head_sha", "head_ref", "head_repo", "title",
      # "body", "ci"}], or nil when the query failed. `head_repo` is nil when the
      # head fork was deleted; `ci` is :failed, :running, :done, or nil (no checks).
      def open_prs
        prs = []
        cursor = nil
        OPEN_PRS_MAX_PAGES.times do
          page = graphql(OPEN_PRS_QUERY, "cursor" => cursor).dig(:viewer, :pullRequests) or
            raise GraphQLError, "the answer has no viewer.pullRequests"
          prs.concat(Array(page[:nodes]).map { |n| open_pr_entry(n) })
          break unless page.dig(:pageInfo, :hasNextPage)
          cursor = page.dig(:pageInfo, :endCursor)
        end
        prs
      rescue Octokit::Error, Faraday::Error, GraphQLError => e
        warn "  ⚠ GitHub open-PR query failed (#{e.class}: #{e.message})"
        nil
      end

      # A query is a read, so a retried POST is safe. String keys on purpose:
      # Octokit takes a symbol `:query` as URL parameters, not as body.
      def graphql(query, variables)
        res = with_retry { @octokit.post("/graphql", "query" => query, "variables" => variables) }.to_attrs
        raise GraphQLError, Array(res[:errors]).map { |e| e[:message] }.join("; ") unless res[:data]
        res[:data]
      end

      def open_pr_entry(node)
        rollup = node.dig(:commits, :nodes, 0, :commit, :statusCheckRollup, :contexts)
        counts = Array(rollup&.dig(:checkRunCountsByState)) + Array(rollup&.dig(:statusContextCountsByState))
        states = counts.select { |c| c[:count].to_i.positive? }.map { |c| c[:state].to_s }
        ci = if states.empty? then nil
             elsif states.intersect?(CI_FAILED_STATES) then :failed
             elsif states.intersect?(CI_RUNNING_STATES) then :running
             else :done
             end
        { "url" => node[:url], "updated_at" => node[:updatedAt], "head_sha" => node[:headRefOid],
          "head_ref" => node[:headRefName], "head_repo" => node.dig(:headRepository, :nameWithOwner),
          "title" => node[:title], "body" => node[:body], "ci" => ci }
      end

      # Replace a PR's description (used to slot in content that needs the PR
      # number, which only exists after creation — e.g. the adopt note).
      def update_pr_body(repo, number, body)
        update_pr(repo, number, body: body)
      end

      # Change a PR's title and/or body in one call (`attrs`: title:, body:).
      def update_pr(repo, number, **attrs)
        with_retry { @octokit.update_pull_request(repo, number, attrs) }
      end

      # Close a pull request without merging it. Needs no push access to the base
      # repo: GitHub lets a PR's own author close it, and opilot only ever closes
      # the PRs it opened itself (gh-agent's "@opilot close").
      def close_pr(repo, number)
        with_retry { @octokit.close_pull_request(repo, number) }
      end

      # Search PRs across GitHub (PRs are issues in the search API). `query` is a
      # GitHub search string, e.g. `repo:opf/openproject is:pr is:open "@opilot"
      # updated:>=2026-06-01`. Returns the matching items (capped to the first
      # page); empty on any search error so one bad query never breaks a poll.
      def search_prs(query, per_page: 50)
        with_retry { @octokit.search_issues(query, per_page: per_page) }.items
      rescue Octokit::Error, Faraday::Error
        []
      end

      # Comments in the PR's main conversation thread (the "issue" timeline).
      def issue_comments(repo, number)
        with_retry { @octokit.issue_comments(repo, number) }
      end

      # Inline review comments anchored to diff lines (a separate stream from the
      # conversation thread above). Includes findings from automated reviewers
      # such as GitHub Copilot.
      def review_comments(repo, number)
        with_retry { @octokit.pull_request_comments(repo, number) }
      end

      # Submitted reviews (the top-level review bodies + verdicts — e.g. Copilot's
      # review summary, a human's "changes requested"). Separate from the inline
      # review_comments above.
      def reviews(repo, number)
        with_retry { @octokit.pull_request_reviews(repo, number) }
      end

      def add_issue_comment(repo, number, body)
        @octokit.add_comment(repo, number, Helpers.cap_comment(body))
      end

      # Post a review carrying inline `suggestion` comments on a PR opilot does
      # not own (`event: COMMENT` — opilot never approves or blocks). `comments`
      # is an array of {path:, line:, side:, body:} hashes (optionally
      # start_line:/start_side: for a multi-line range); each body wraps a
      # ```suggestion block the author applies with one click, landing as their
      # own commit. Anchored to `commit_id` (the reviewed head SHA) so the lines
      # resolve against the diff opilot actually read. No push access needed.
      def create_review(repo, number, commit_id:, body:, comments:)
        with_retry do
          @octokit.create_pull_request_review(
            repo, number, commit_id: commit_id, event: "COMMENT", body: Helpers.cap_comment(body), comments: comments
          )
        end
      end

      # Reply to an inline review comment, keeping the reply in its thread;
      # returns the new comment.
      def reply_to_review_comment(repo, number, body, in_reply_to)
        @octokit.create_pull_request_comment_reply(repo, number, Helpers.cap_comment(body), in_reply_to)
      end

      # Add an emoji reaction (default 👀) to a PR comment, acknowledging that
      # opilot saw it before it starts working. `kind` is :issue (conversation
      # thread) or :review (inline diff comment) — they live on different
      # endpoints. Best-effort: a failed reaction must never block handling.
      def react(repo, comment_id, kind:, content: "eyes")
        if kind == :review
          @octokit.create_pull_request_review_comment_reaction(repo, comment_id, content)
        else
          @octokit.create_issue_comment_reaction(repo, comment_id, content)
        end
      rescue Octokit::Error, Faraday::Error
        nil
      end

      # ── CI: check runs, annotations, and workflow-job logs ──────────────────
      # All used only by gh-agent's CI-fix path (opilot's own PRs). Each returns
      # an empty/nil result on an Octokit error so one flaky CI lookup never
      # breaks a poll.

      # Every check run reported for a commit (head SHA), with status/conclusion,
      # name, id, and output summary. The unified Checks API covers GitHub Actions
      # and most third-party CI. Fully paginated: Octokit's auto_paginate is off by
      # default, so without this a commit with >30 checks (OpenProject easily has
      # that) would be silently truncated to the first page — dropping failures or
      # mis-reading the commit as green.
      def check_runs(repo, ref)
        with_retry { paginated { @octokit.check_runs_for_ref(repo, ref, per_page: 100).check_runs } }
      rescue Octokit::Error, Faraday::Error
        []
      end

      # A check run's annotations (file/line/message) — what lint and most test
      # problem-matchers surface as. Skipped when a check has none.
      def check_run_annotations(repo, check_run_id)
        with_retry { @octokit.check_run_annotations(repo, check_run_id) }
      rescue Octokit::Error, Faraday::Error
        []
      end

      # The Actions workflow runs for a commit (head SHA) — the entry point for
      # reaching the failed jobs' logs.
      def workflow_runs(repo, head_sha)
        with_retry { paginated { @octokit.repository_workflow_runs(repo, head_sha: head_sha, per_page: 100).workflow_runs } }
      rescue Octokit::Error, Faraday::Error
        []
      end

      def workflow_run_jobs(repo, run_id)
        with_retry { paginated { @octokit.workflow_run_jobs(repo, run_id, per_page: 100).jobs } }
      rescue Octokit::Error, Faraday::Error
        []
      end

      # The plain-text log of a single failed job, trimmed to its tail (the
      # failing section is at the end). `workflow_run_job_logs` returns a
      # short-lived redirect URL to blob storage; we fetch it and keep the last
      # `tail` lines, byte-capped so a runaway log can't blow up the prompt.
      def job_log(repo, job_id, tail: 400, max_bytes: 50_000)
        url = with_retry { @octokit.workflow_run_job_logs(repo, job_id) }
        return nil unless url
        uri = URI.parse(url.to_s)
        text = uri.open(&:read).to_s
        text = (text.byteslice(-max_bytes..) || text) if text.bytesize > max_bytes
        text.scrub.lines.last(tail).join
      rescue StandardError
        nil
      end

      # The PR number embedded in a opilot-stored PR URL
      # ("https://github.com/owner/repo/pull/123" → 123), or nil.
      def self.pr_number_from_url(url)
        url.to_s[%r{/pull/(\d+)\b}, 1]&.to_i
      end

      def self.repo_from_url(url)
        url.to_s[%r{github\.com/([^/]+/[^/]+)/pull/\d+}, 1]
      end
    end
  end
end
