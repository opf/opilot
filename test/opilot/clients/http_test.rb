require_relative "../../test_helper"

module OPilot
  class Clients::HTTPTest < Minitest::Test
    URL = "https://example.openproject.com/api/v3/test"

    def test_encode_filters_uri_encodes
      encoded = Clients::HTTP.encode_filters('[{"status":{"operator":"=","values":["1"]}}]')
      refute_includes encoded, "["
      refute_includes encoded, "{"
      refute_includes encoded, " "
    end

    def test_a_retry_warning_names_the_target_but_never_the_query
      url = "http://homeserver.test:8008/_matrix/whoami?token=secret"
      stub_request(:get, url).to_raise(Errno::ECONNREFUSED)
      _, err = capture_io do
        assert_raises(Clients::HTTP::Error) { Clients::HTTP.get(url, token: nil) }
      end
      assert_includes err, "Errno::ECONNREFUSED from GET http://homeserver.test:8008/_matrix/whoami (attempt 1)"
      refute_includes err, "secret"
    end

    def test_get_returns_status_and_body
      stub_request(:get, URL).to_return(status: 200, body: "hello")
      code, body = Clients::HTTP.get(URL, token: "tok")
      assert_equal 200, code
      assert_equal "hello", body
    end

    def test_get_basic_auth_uses_apikey
      stub_request(:get, URL)
        .with(basic_auth: ["apikey", "mytoken"])
        .to_return(status: 200, body: "ok")
      code, = Clients::HTTP.get(URL, token: "mytoken")
      assert_equal 200, code
    end

    def test_get_json_parses_body
      stub_request(:get, URL).to_return(status: 200, body: '{"total":5}')
      code, parsed = Clients::HTTP.get_json(URL, token: "tok")
      assert_equal 200, code
      assert_equal 5, parsed["total"]
    end

    def test_get_json_returns_nil_on_malformed_body
      stub_request(:get, URL).to_return(status: 200, body: "not json at all")
      code, parsed = Clients::HTTP.get_json(URL, token: "tok")
      assert_equal 200, code
      assert_nil parsed
    end

    def test_get_json_non_200_returns_code_and_nil
      stub_request(:get, URL).to_return(status: 404, body: '{"error":"not found"}')
      code, _parsed = Clients::HTTP.get_json(URL, token: "tok")
      assert_equal 404, code
    end


    def test_get_raises_http_error_on_network_failure
      stub_request(:get, URL).to_raise(SocketError.new("connection refused"))
      assert_raises(Clients::HTTP::Error) { Clients::HTTP.get(URL, token: "tok") }
    end

    def test_get_returns_code_on_persistent_retryable_status
      stub_request(:get, URL).to_return(status: 503, body: "unavailable")
      code, body = Clients::HTTP.get(URL, token: "tok")
      assert_equal 503, code
      assert_equal "unavailable", body
    end

    def test_get_retries_then_succeeds_on_transient_status
      stub_request(:get, URL)
        .to_return(status: 503, body: "down").then
        .to_return(status: 200, body: "ok")
      code, body = Clients::HTTP.get(URL, token: "tok")
      assert_equal 200, code
      assert_equal "ok", body
    end

    def test_every_request_names_opilot_in_the_user_agent
      stub_request(:get, URL).with(headers: { "User-Agent" => Clients::HTTP::USER_AGENT })
                             .to_return(status: 200, body: "{}")
      assert_equal 200, Clients::HTTP.get_json(URL, token: "tok").first
    end
  end
end
