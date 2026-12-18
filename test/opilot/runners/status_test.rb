require_relative "../../test_helper"
require "tmpdir"

module OPilot
  class StatusRunnerTest < Minitest::Test
    include TestFixtures
    API = %r{https://op\.example\.com/api/v3/}

    def setup
      @tmpdir = Dir.mktmpdir
      @ctx = build_ctx(@tmpdir)
    end

    def teardown
      FileUtils.rm_rf(@tmpdir)
    end

    def json(body) = { status: 200, headers: { "Content-Type" => "application/json" }, body: JSON.generate(body) }

    def collection(elements) = json("total" => elements.length, "count" => elements.length,
                                     "_embedded" => { "elements" => elements })

    def stub_wps(project_id, elements)
      filters = Clients::OpenProject::Query.filter("project", "=", project_id)
      stub_request(:get, %r{#{API}work_packages})
        .with(query: hash_including("filters" => filters))
        .to_return(collection(elements))
    end

    def stub_instance(memberships: collection([]))
      stub_request(:get, %r{#{API}users/me}).to_return(json("id" => 557, "name" => "Chomper"))
      stub_request(:get, %r{#{API}projects}).to_return(collection([
        { "id" => 1, "identifier" => "MEM", "name" => "Member project",
          "_links" => { "createWorkPackage" => { "href" => "/api/v3/projects/1/work_packages/form" } } },
        { "id" => 2, "identifier" => "PUB", "name" => "Public project", "_links" => {} },
        { "id" => 3, "identifier" => "EMPTY", "name" => "Empty project", "_links" => {} }
      ]))
      stub_request(:get, %r{#{API}memberships}).to_return(memberships)
      stub_wps(1, [{ "id" => 10, "_links" => { "addComment" => { "href" => "x" } } }])
      stub_wps(2, [{ "id" => 20, "_links" => {} }])
      stub_wps(3, [])
    end

    def run_status
      out, = capture_io { Runners::Status.new(@ctx).run }
      out.gsub(/\e\[[\d;]*m/, "")
    end

    def test_access_lists_each_project_with_role_comment_and_create
      stub_instance(memberships: collection([
        { "_links" => { "project" => { "href" => "/api/v3/projects/1" },
                        "roles" => [{ "title" => "Member" }, { "title" => "Reader" }] } }
      ]))
      out = run_status

      assert_includes out, "OpenProject access — https://op.example.com as Chomper (user 557)"
      assert_includes out, "3 project(s) visible"
      assert_match(/MEM\s+Member project\s+Member, Reader\s+yes\s+yes/, out)
      assert_match(/PUB\s+Public project\s+not a member\s+no\s+no/, out)
      assert_match(/EMPTY\s+Empty project\s+not a member\s+\?\s+no/, out, "no work package to check")
    end

    def test_a_failed_membership_read_shows_unknown_roles_not_no_membership
      stub_instance(memberships: { status: 403, body: "{}" })
      out = run_status

      assert_match(/MEM\s+Member project\s+\?\s+yes\s+yes/, out)
      refute_includes out, "not a member"
    end

    def test_a_failed_comment_check_marks_only_its_own_project
      stub_instance
      filters = Clients::OpenProject::Query.filter("project", "=", 1)
      stub_request(:get, %r{#{API}work_packages})
        .with(query: hash_including("filters" => filters)).to_raise(SocketError)
      out = nil
      capture_io { out = run_status }

      assert_match(/MEM\s+Member project\s+not a member\s+\?\s+yes/, out)
      assert_match(/PUB\s+Public project\s+not a member\s+no\s+no/, out, "the other checks still ran, in order")
    end

    def test_a_failed_project_read_is_reported_and_the_local_list_still_prints
      stub_request(:get, %r{#{API}users/me}).to_return(json("id" => 557, "name" => "Chomper"))
      stub_request(:get, %r{#{API}projects}).to_return(status: 500, body: "{}")
      stub_request(:get, %r{#{API}memberships}).to_return(collection([]))
      out = run_status

      assert_includes out, "Nothing yet."
      assert_match(/OpenProject access: could not read it \(.*500/, out)
    end
  end
end
