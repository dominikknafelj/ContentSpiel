# Browser requests the test answers itself, when it chooses: each request
# whose URL matches `pattern` is paused in Chrome (the Fetch domain) and
# handed to the block, and stays paused until the test continues or answers
# it, from the block or later, from another thread.
#
# Built on the raw `Fetch.requestPaused` event and Chrome's own
# `Fetch.enable`, never on Ferrum's interception: Ferrum continues a request
# that no `:request` handler continued, answered or aborted as soon as its
# handlers have run, and from 1.0 `network.intercept` turns that handling on
# by itself, so a request kept to be answered later is continued under the
# test (Chrome then refuses the test's own continue, "Invalid state for
# continueInterceptedRequest"), and a test of a slow or stale answer goes on
# passing while it tests nothing.
#
# Requests that match the pattern but that the block leaves alone stay paused:
# a block that wants only some of them continues the others itself.
module PausedRequests
  #
  # A request the page has already ended while it was paused (a script's
  # `AbortController`, a navigation) is gone from Chrome, which answers its
  # continue or answer with "Invalid InterceptionId": that is no failure of
  # the test, so both return quietly.
  Request = Data.define(:browser, :id, :url, :post_data, :network_id) do
    def match?(pattern) = pattern.match?(url)

    def continue = send_unless_gone("Fetch.continueRequest")

    def respond(status:, body:, headers: {})
      send_unless_gone("Fetch.fulfillRequest", responseCode: status, body: Base64.strict_encode64(body),
        responseHeaders: headers.map { |name, value| { name:, value: } })
    end

    private
      def send_unless_gone(command, **params)
        browser.command(command, requestId: id, **params)
      rescue Ferrum::BrowserError => error
        raise unless error.message.include?("Invalid InterceptionId")
      end
  end

  # Starts pausing; `stop_pausing_requests` (in an `ensure`) ends it.
  def pause_requests(pattern, &handle)
    browser = page.driver.browser.page
    @paused_requests = browser.on("Fetch.requestPaused") do |params|
      handle.call(Request.new(browser:, id: params["requestId"], url: params.dig("request", "url"),
        post_data: params.dig("request", "postData"), network_id: params["networkId"]))
    end
    browser.command("Fetch.enable", patterns: [ { urlPattern: pattern } ])
  end

  def stop_pausing_requests
    browser = page.driver.browser.page
    browser.command("Fetch.disable")
    browser.off("Fetch.requestPaused", @paused_requests) if @paused_requests
    @paused_requests = nil
  end
end
