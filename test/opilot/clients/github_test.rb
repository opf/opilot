require_relative "../../test_helper"

module OPilot
  module Clients
    class GitHubTest < Minitest::Test
      def test_protected_branch_matches_dev_and_release
        assert GitHub.protected_branch?("dev")
        assert GitHub.protected_branch?("release")
        assert GitHub.protected_branch?("release/13.0")
        assert GitHub.protected_branch?("release-candidate")
      end

      def test_protected_branch_allows_fix_branches
        refute GitHub.protected_branch?("bug/42-fix-thing")
        refute GitHub.protected_branch?("develop")
        refute GitHub.protected_branch?("feature/release-notes")
      end

      def test_push_branch_refuses_protected_branch_without_invoking_git
        gh = GitHub.new("token")
        # Fail loudly if the guard lets us reach the actual push.
        gh.define_singleton_method(:system) { |*| flunk("git push must not run for a protected branch") }

        err = assert_raises(RuntimeError) do
          gh.push_branch("owner/repo", branch: "dev", worktree_path: Pathname("/tmp"))
        end
        assert_match(/protected branch/, err.message)
      end

      def test_author_identity_uses_the_bot_github_noreply_email
        stub_request(:get, "https://api.github.com/user").to_return(
          status: 200, headers: { "Content-Type" => "application/json" },
          body: JSON.generate("login" => "opilot-bot", "id" => 4242, "name" => "OPilot Bot")
        )
        name, email = GitHub.new("token").author_identity
        assert_equal "OPilot Bot", name
        assert_equal "4242+opilot-bot@users.noreply.github.com", email
      end

      def test_create_draft_pr_enables_maintainer_edits
        stub = stub_request(:post, "https://api.github.com/repos/opf/openproject/pulls")
               .with(body: hash_including("draft" => true, "maintainer_can_modify" => true))
               .to_return(status: 201, headers: { "Content-Type" => "application/json" },
                          body: JSON.generate("html_url" => "https://github.com/opf/openproject/pull/9"))

        url = GitHub.new("token").create_draft_pr(
          "opf/openproject", base: "dev", head: "opilot-bot:bug/42-x", title: "T", body: "B"
        )
        assert_equal "https://github.com/opf/openproject/pull/9", url
        assert_requested(stub)
      end

      def test_create_draft_pr_can_disable_maintainer_edits_for_same_repo
        stub = stub_request(:post, "https://api.github.com/repos/opf/openproject/pulls")
               .with(body: hash_including("draft" => true, "maintainer_can_modify" => false))
               .to_return(status: 201, headers: { "Content-Type" => "application/json" },
                          body: JSON.generate("html_url" => "https://github.com/opf/openproject/pull/9"))

        GitHub.new("token").create_draft_pr(
          "opf/openproject", base: "dev", head: "opf:bug/42-x", title: "T", body: "B",
          maintainer_can_modify: false
        )
        assert_requested(stub)
      end

      def test_comments_and_replies_are_capped_below_githubs_limit
        long = "word\n" * 20_000
        bodies = []
        capture = ->(req) { bodies << JSON.parse(req.body)["body"]; true }
        stub_request(:post, "https://api.github.com/repos/o/r/issues/7/comments")
          .with(&capture).to_return(status: 201, body: "{}")
        stub_request(:post, "https://api.github.com/repos/o/r/pulls/7/comments")
          .with(&capture).to_return(status: 201, body: "{}")

        gh = GitHub.new("token")
        gh.add_issue_comment("o/r", 7, long)
        gh.reply_to_review_comment("o/r", 7, long, 22)

        assert_equal 2, bodies.length
        bodies.each do |b|
          assert_operator b.length, :<=, Helpers::COMMENT_MAX_CHARS
          assert b.end_with?(Helpers::COMMENT_CUT_NOTE)
        end
      end

      def test_react_routes_issue_and_review_comments_to_their_endpoints
        issue  = stub_request(:post, "https://api.github.com/repos/o/r/issues/comments/11/reactions")
                 .with(body: hash_including("content" => "eyes")).to_return(status: 201, body: "{}")
        review = stub_request(:post, "https://api.github.com/repos/o/r/pulls/comments/22/reactions")
                 .with(body: hash_including("content" => "eyes")).to_return(status: 201, body: "{}")

        gh = GitHub.new("token")
        gh.react("o/r", 11, kind: :issue)
        gh.react("o/r", 22, kind: :review)

        assert_requested(issue)
        assert_requested(review)
      end

      def test_react_swallows_errors_so_it_never_blocks_handling
        stub_request(:post, "https://api.github.com/repos/o/r/issues/comments/11/reactions")
          .to_return(status: 403, body: "{}")
        assert_nil GitHub.new("token").react("o/r", 11, kind: :issue)
      end

      def test_search_prs_retries_a_dropped_connection_then_succeeds
        # A dropped connection mid-poll surfaces as Faraday::ConnectionFailed —
        # not an Octokit::Error — and used to crash the whole agent loop. The
        # client must retry it and recover.
        stub = stub_request(:get, %r{https://api\.github\.com/search/issues})
               .to_raise(Faraday::ConnectionFailed.new("end of file reached"))
               .then.to_return(status: 200, headers: { "Content-Type" => "application/json" },
                               body: JSON.generate("items" => [{ "number" => 5 }]))

        items = GitHub.new("token").search_prs("repo:o/r is:pr is:open")
        assert_equal [5], items.map(&:number)
        assert_requested(stub, times: 2)
      end

      def test_search_prs_degrades_to_empty_when_retries_exhausted
        # Persistent connection failure: after exhausting retries it must return
        # [] rather than raise, so one bad poll never breaks the loop.
        stub_request(:get, %r{https://api\.github\.com/search/issues})
          .to_raise(Faraday::ConnectionFailed.new("end of file reached"))
        assert_equal [], GitHub.new("token").search_prs("repo:o/r is:pr is:open")
      end

      def test_pull_request_retries_a_transient_server_error
        stub = stub_request(:get, "https://api.github.com/repos/o/r/pulls/7")
               .to_return(status: 502, body: "{}")
               .then.to_return(status: 200, headers: { "Content-Type" => "application/json" },
                               body: JSON.generate("number" => 7, "title" => "T"))

        pr = GitHub.new("token").pull_request("o/r", 7)
        assert_equal 7, pr.number
        assert_requested(stub, times: 2)
      end
      def gql_page(nodes, next_cursor: nil)
        { status: 200, headers: { "Content-Type" => "application/json" },
          body: JSON.generate("data" => { "viewer" => { "pullRequests" => {
            "pageInfo" => { "hasNextPage" => !next_cursor.nil?, "endCursor" => next_cursor },
            "nodes" => nodes } } }) }
      end

      def gql_node(url, runs: [], statuses: [])
        { "url" => url, "updatedAt" => "2026-06-18T18:00:00Z", "headRefOid" => "abc",
          "headRefName" => "bug/1-x", "title" => "T", "body" => "B", "headRepository" => { "nameWithOwner" => "me/r" },
          "commits" => { "nodes" => [{ "commit" => { "statusCheckRollup" => { "contexts" => {
            "checkRunCountsByState" => runs, "statusContextCountsByState" => statuses } } } }] } }
      end

      def test_open_prs_sends_the_query_in_the_body_and_follows_pages
        stub = stub_request(:post, "https://api.github.com/graphql")
               .with { |req| JSON.parse(req.body).key?("query") && !req.uri.query }
               .to_return(gql_page([gql_node("https://github.com/o/r/pull/1")], next_cursor: "c1"))
               .then.to_return(gql_page([gql_node("https://github.com/me/r/pull/2")]))
        prs = GitHub.new("token").open_prs
        assert_equal %w[https://github.com/o/r/pull/1 https://github.com/me/r/pull/2], prs.map { |p| p["url"] }
        assert_equal %w[abc bug/1-x me/r T B], prs.first.values_at("head_sha", "head_ref", "head_repo", "title", "body")
        assert_requested(stub, times: 2)
      end

      def test_open_prs_reduces_the_check_counts_to_one_ci_state
        node = ->(runs) { gql_node("u", runs: runs.map { |s, n| { "state" => s, "count" => n } }) }
        stub_request(:post, "https://api.github.com/graphql").to_return(gql_page([
          node.({ "SUCCESS" => 3, "IN_PROGRESS" => 2 }),
          node.({ "FAILURE" => 1, "IN_PROGRESS" => 2 }),
          node.({ "SUCCESS" => 3, "FAILURE" => 0 }),
          node.({})
        ]))
        assert_equal [:running, :failed, :done, nil], GitHub.new("token").open_prs.map { |p| p["ci"] }
      end

      def test_open_prs_is_nil_on_a_graphql_error
        stub_request(:post, "https://api.github.com/graphql")
          .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                     body: JSON.generate("errors" => [{ "message" => "bad" }]))
        assert_nil GitHub.new("token").open_prs
      end
    end
  end
end
