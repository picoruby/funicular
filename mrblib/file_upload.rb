module Funicular
  module FileUpload
    # Kept for applications that call it: upload_with_formdata needed a JS
    # helper once. It sends through Funicular::HTTP now, and there is
    # nothing to mount.
    def self.mount
      nil
    end

    # Select a file from input element and generate preview
    # @param input_id [String] DOM element ID of the file input
    # @param block [Proc] Callback with preview data URL (or nil if no file)
    def self.select_file_with_preview(input_id, &block)
      input = JS.document.getElementById(input_id)
      return block.call(nil, nil) unless input

      # @type var files: Array[JS::Object]
      files = input[:files]
      if !files || files.length.to_i == 0
        return block.call(nil, nil)
      end

      file = files[0]

      # Use URL.createObjectURL instead of FileReader for preview
      # This is simpler and doesn't require async callbacks
      if file.nil?
        raise "Selected file is nil"
      else
        url = JS.global[:URL]
        if url.is_a?(JS::Object)
          preview_url = url.createObjectURL(file)
        else
          preview_url = nil
        end
      end

      # Call the block with file and preview URL
      # @type var preview_url: String
      block.call(file, preview_url) if block
    end

    # Upload data with FormData (supports file upload)
    # @param url [String] Upload URL
    # @param fields [Hash] Form fields to include
    # @param file_field [String] Name of the file field
    # @param file [JS::Object] File object from input element
    # @param method [String] HTTP method; PATCH is the historical default
    # @param block [Proc] Callback with response data
    #
    # The request goes through Funicular::HTTP (form:), as every other
    # request does: the task waits for the response with no time limit of
    # its own. The block takes the response body, a Hash. On a failure the
    # Hash has an "error" or an "errors" key: the body of an error response
    # when it is a Hash with one of them, {"error" => "HTTP 500"} for an
    # error status with another body, and {"error" => "network error: ..."}
    # when no response came. For the status code itself, call
    # Funicular::HTTP.post(url, form: ...) and read the Response.
    def self.upload_with_formdata(url, fields: {}, file_field: nil, file: nil, method: "PATCH", &block)
      form = {} #: Hash[String, untyped]
      fields.each { |name, value| form[name.to_s] = value }
      form[file_field.to_s] = file if file_field && file

      settle = ->(response) {
        data = response.data
        result = if data.is_a?(Hash)
          if !response.ok && !data["error"] && !data["errors"]
            data.merge({ "error" => "HTTP #{response.status}" })
          else
            data
          end
        elsif response.ok
          {} #: Hash[untyped, untyped]
        else
          { "error" => "HTTP #{response.status}" }
        end
        block.call(result) if block
      }

      case method.to_s.upcase
      when "PATCH" then Funicular::HTTP.patch(url, form: form, &settle)
      when "POST" then Funicular::HTTP.post(url, form: form, &settle)
      when "PUT" then Funicular::HTTP.put(url, form: form, &settle)
      else
        raise ArgumentError,
          "upload_with_formdata sends PATCH, POST or PUT, not #{method.inspect}"
      end
    end

    # Helper: Store file in global variable for later use
    def self.store_file(input_id, storage_key = '_selectedFile')
      input = JS.document.getElementById(input_id)
      return nil unless input

      # @type var files: Array[JS::Object]
      files = input[:files]
      if !files || files.length.to_i == 0
        JS.global[storage_key] = nil
        return nil
      end

      file = files[0]
      JS.global[storage_key] = file
      file
    end

    # Helper: Retrieve stored file
    def self.retrieve_file(storage_key = '_selectedFile')
      file = JS.global[storage_key]
      JS.global[storage_key] = nil if file
      if file.is_a?(JS::Object)
        file
      else
        nil
      end
    end
  end
end
