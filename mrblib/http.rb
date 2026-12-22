module Funicular
  module HTTP
    class Response
      attr_reader :data, :status, :ok, :etag

      # Every mainstream HTTP client calls the payload `body`; keep
      # that name working alongside `data`.
      alias body data

      # etag and cache_control are the raw response header values (nil
      # when absent). A 304 carries no body: data is nil there.
      def initialize(status, data, etag = nil, cache_control = nil)
        @status = status
        @ok = @status >= 200 && @status < 300
        @data = data
        @etag = etag
        @cache_control = cache_control
      end

      # 304 Not Modified: the representation the client already holds
      # is current. Not an error, and not a body either.
      def not_modified?
        @status == 304
      end

      # The server asked that this representation not be stored
      # (Cache-Control: no-store): the caller must not remember its
      # ETag.
      def no_store?
        cc = @cache_control
        return false unless cc
        cc.to_s.downcase.include?("no-store")
      end

      # True for a status that is not 2xx, and for a 2xx body that has
      # something under "error" or "errors". An empty value there (nil,
      # false, "", [] or {}) is no error: a record may have an attribute
      # with one of these names.
      def error?
        return false if not_modified?
        return true unless @ok
        data = @data
        return false unless data.is_a?(Hash)
        error_value?(data["error"]) || error_value?(data["errors"])
      end

      # errors may be a String, an Array of messages, or -- the
      # ActiveModel::Errors#as_json shape -- a Hash of attribute name
      # to messages. Every shape flattens to one String here; Model
      # keeps the Hash shape as a Funicular::Model::Errors.
      # A response that is an error always has a message: when the body
      # has none (an HTML error page, an empty body, an empty value), the
      # message is the status, "HTTP 500". nil when error? is false.
      def error_message
        message = __body_error_message
        return message if message
        error? ? "HTTP #{@status}" : nil
      end

      # The message of the body alone. nil when the body has none: no
      # such key, or an empty value.
      def __body_error_message
        data = @data
        return nil unless data.is_a?(Hash)
        error = data["error"]
        return error if error_value?(error)
        errors = data["errors"]
        return nil unless error_value?(errors)
        if errors.is_a?(Array)
          errors.join(", ")
        elsif errors.is_a?(Hash)
          parts = [] #: Array[String]
          errors.each do |attribute, messages|
            list = messages.is_a?(Array) ? messages.join(", ") : messages.to_s
            parts << "#{attribute} #{list}"
          end
          parts.join("; ")
        else
          errors
        end
      end

      private

      # False for nil, false, "", [] and {}.
      def error_value?(value)
        return false if value.nil? || value == false
        return !value.empty? if value.is_a?(String) || value.is_a?(Array) || value.is_a?(Hash)
        true
      end
    end

    # headers: extra request headers (e.g. "If-None-Match" for a
    # conditional GET); nil sends none.
    def self.get(url, headers: nil, &block)
      request("GET", url, nil, headers, &block)
    end

    # post, patch and put take the body in one of three shapes:
    #
    #   HTTP.post(url, { title: "x" })               # a Hash: sent as JSON
    #   HTTP.post(url, form: { title: "x", file: f })  # multipart/form-data
    #   HTTP.post(url, form_data)                     # a JS FormData, as it is
    #
    # form: is how a file travels: a JS File or Blob stays a JS object, so
    # its bytes never become a Ruby String. The keys follow the Rails
    # parameter names: a Hash value makes "doc[title]", an Array value
    # makes "tags[]", nil is not sent, and every other value is sent as
    # its to_s.
    def self.post(url, body = nil, form: nil, &block)
      request("POST", url, body, nil, form, &block)
    end

    def self.patch(url, body = nil, form: nil, &block)
      request("PATCH", url, body, nil, form, &block)
    end

    def self.delete(url, &block)
      request("DELETE", url, nil, &block)
    end

    def self.put(url, body = nil, form: nil, &block)
      request("PUT", url, body, nil, form, &block)
    end

    # Get CSRF token from meta tag
    # Note: Don't cache the token - Rails may rotate it after each request
    def self.csrf_token
      meta = JS.document.querySelector('meta[name="csrf-token"]')
      if meta
        token_obj = meta.getAttribute('content')
        token_obj ? token_obj.to_s : nil
      else
        nil
      end
    end

    class << self
      private

      def parse_response_body(text)
        return nil if text.nil?

        body = text.to_s
        return nil if body.empty?

        JSON.parse(body)
      rescue
        body
      end

      # A JS FormData of the fields (see HTTP.post for the key rules).
      def form_data(fields)
        form_data_class = JS.global[:FormData] #: untyped
        data = form_data_class.new #: untyped
        fields.each { |key, value| append_form_value(data, key.to_s, value) }
        data
      end

      def append_form_value(data, key, value)
        if JS::Object === value
          # A File or a Blob: the browser reads its bytes.
          data.append(key, value)
        elsif value.is_a?(Hash)
          value.each { |k, v| append_form_value(data, "#{key}[#{k}]", v) }
        elsif value.is_a?(Array)
          value.each { |v| append_form_value(data, "#{key}[]", v) }
        elsif !value.nil?
          data.append(key, value.to_s)
        end
      end

      # fetch with a JS object as the body. JS::Object#fetch passes its
      # options as JSON, which cannot carry a FormData: this calls the JS
      # function with an options object made here.
      def fetch_js_body(method, url, headers, js_body)
        options = JS.global.create_object
        options[:method] = method
        options[:credentials] = "include"
        options[:body] = js_body
        unless headers.empty?
          js_headers = JS.global.create_object
          headers.each { |name, value| js_headers[name.to_sym] = value }
          options[:headers] = js_headers
        end
        js_fetch = JS.global[:fetch] #: untyped
        js_fetch.call(url, options).await
      end

      # The Response of a JS fetch response. The epoch decides BEFORE the
      # body is touched. fetch resolves once the headers arrive -- which
      # is all this check needs -- but to_binary can still fail on an
      # interrupted body stream, and the caller's rescue would then
      # settle with a network error without ever processing the
      # mismatch: the page would stay non-terminal and free to issue
      # another request under the NEW session.
      def read_response(response)
        if Funicular::DB.__session_epoch_ok?(response_epoch(response))
          # @type var status: Integer
          status = response.status.to_i
          json_text = response.to_binary
          data = parse_response_body(json_text)
          Response.new(status, data,
            response_header(response, "ETag"),
            response_header(response, "Cache-Control"))
        else
          # The session changed under this page (docs decision 13):
          # the response is DISCARDED, and the caller settles with
          # an error instead of applying stale-session data.
          session_changed_response
        end
      end

      def request(method, url, body, extra_headers = nil, form = nil, &block)
        # A terminal page must not TALK to the server either (docs
        # decision 13): discarding the response is not enough, because
        # the request itself would already have executed under the NEW
        # session's cookies -- an old screen's click could mutate
        # another user's data. Refused BEFORE the fetch; the callback
        # still settles exactly once.
        if Funicular::DB.session_terminated?
          block.call(session_changed_response) if block
          return nil
        end
        # @type var options: Hash[Symbol, String | Hash[String, String]]
        options = { method: method, credentials: "include" }

        headers = {} #: Hash[String, String]

        # A FormData body carries no Content-Type of ours: the browser
        # writes the multipart one, with its boundary.
        js_body = nil
        if form
          js_body = form_data(form)
        elsif JS::Object === body
          js_body = body
        elsif body
          headers["Content-Type"] = "application/json"
          options[:body] = JSON.generate(body)
        end

        if method != "GET"
          token = csrf_token
          headers["X-CSRF-Token"] = token if token
        end

        if extra_headers
          extra_headers.each { |name, value| headers[name.to_s] = value.to_s }
        end

        options[:headers] = headers unless headers.empty?

        settled = false
        begin
          if js_body
            http_response = read_response(fetch_js_body(method, url, headers, js_body))
            settled = true
            block.call(http_response) if block
          else
            JS.global.fetch(url, options) do |response|
              http_response = read_response(response)
              settled = true
              block.call(http_response) if block
            end
          end
        rescue => e
          # Exactly-once settle: a rejected fetch (network failure,
          # invalid URL) must still deliver a response -- a hanging
          # callback would hang the schema barrier and every REST
          # caller. An exception out of the caller's OWN block must
          # NOT settle a second time. It is re-raised into the JS
          # bridge, where it can vanish silently, so name the culprit
          # on the console first: a swallowed typo in a response
          # handler otherwise just freezes the page in its loading
          # state.
          # A component that raised in the callback (a render of a patch)
          # reported the exception already, with its own name: one
          # exception is one line on the console.
          if settled
            unless Funicular.component_error_place(e)
              Funicular.report_error("the callback of #{method} #{url}", e)
            end
            raise e
          end
          settled = true
          if block
            block.call(Response.new(0,
              { "error" => "network error: #{e.class}: #{e.message}" }))
          end
        end
      end

      def session_changed_response
        Response.new(0,
          { "error" => "the session changed; this page is " \
                       "terminal (reload to continue)" })
      end

      # The X-Funicular-Epoch response header, nil when absent (no
      # headers surface, no such header, or a null value through the
      # JS bridge).
      def response_epoch(response)
        response_header(response, "X-Funicular-Epoch")
      end

      # One response header as a String, nil when absent (no headers
      # surface, no such header, or a null value through the JS bridge).
      def response_header(response, name)
        # @type var raw: untyped
        raw = response
        value = raw[:headers].get(name).to_s
        return nil if value.empty?
        return nil if value == "null" || value == "undefined"
        value
      rescue
        nil
      end
    end
  end
end
