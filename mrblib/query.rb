require 'uri'

module Funicular
  # The query string of a URL, with the Rails parameter names:
  #
  #   open=1                  { open: "1" }
  #   ids[]=1&ids[]=2         { ids: ["1", "2"] }
  #   f[status]=done&f[n]=2   { f: { status: "done", n: "2" } }
  #
  # Query.parse reads what the Router hands to a page as props, and
  # Query.build writes what a route helper and a Model GET append to a
  # path. A value read from a URL is always a String.
  module Query
    # search: "?a=1&b=2", "a=1&b=2", "" or nil. Keys become Symbols.
    def self.parse(search)
      result = {} #: Hash[Symbol, untyped]
      text = search.to_s
      text = text[1..-1].to_s if text.start_with?("?")
      return result if text.empty?

      pairs = text.split("&")
      i = 0
      while i < pairs.length
        pair = pairs[i]
        i += 1
        next if pair.empty?
        eq = pair.index("=")
        raw_key = eq ? pair[0, eq].to_s : pair
        raw_value = eq ? pair[(eq + 1)..-1].to_s : ""
        key = URI.decode_www_form_component(raw_key)
        next if key.empty?
        store(result, key, URI.decode_www_form_component(raw_value))
      end
      result
    end

    # "a=1&ids%5B%5D=2", with no leading "?". nil values are not written.
    def self.build(params)
      pairs = [] #: Array[String]
      params.each { |key, value| collect(pairs, key.to_s, value) }
      pairs.join("&")
    end

    # path with the query of params, or path alone when nothing is written.
    def self.append(path, params)
      return path if params.nil? || params.empty?
      query = build(params)
      return path if query.empty?
      "#{path}#{path.include?('?') ? '&' : '?'}#{query}"
    end

    class << self
      private

      def collect(pairs, key, value)
        if value.is_a?(Hash)
          value.each { |k, v| collect(pairs, "#{key}[#{k}]", v) }
        elsif value.is_a?(Array)
          value.each { |v| collect(pairs, "#{key}[]", v) }
        elsif !value.nil?
          pairs << "#{URI.encode_www_form_component(key)}=#{URI.encode_www_form_component(value.to_s)}"
        end
      end

      # key is "name", "name[]", "name[a]", "name[a][b]" or "name[a][]".
      # A key with brackets that do not pair up is one plain name.
      def store(container, key, value)
        open = key.index("[")
        if open.nil? || open == 0 || !key.end_with?("]")
          container[key.to_sym] = value
          return
        end
        name = key[0, open].to_s
        inner = key[(open + 1)..-2].to_s
        assign(container, name.to_sym, bracket_parts(inner), value)
      end

      # "a][b" -> ["a", "b"], "" -> [""] (the part of "name[]").
      def bracket_parts(inner)
        parts = [] #: Array[String]
        rest = inner
        while true
          cut = rest.index("][")
          if cut.nil?
            parts << rest
            break
          end
          parts << rest[0, cut].to_s
          rest = rest[(cut + 2)..-1].to_s
        end
        parts
      end

      def assign(container, name, parts, value)
        if parts.empty?
          container[name] = value
          return
        end
        part = parts[0]
        rest = parts[1..-1] || []
        if part == ""
          list = container[name]
          unless list.is_a?(Array)
            list = [] #: Array[untyped]
            container[name] = list
          end
          if rest.empty?
            list << value
          else
            # "rows[][id]=1&rows[][n]=a&rows[][id]=2": a key that the last
            # Hash already has starts the next Hash.
            last = list.last
            next_key = rest[0].to_sym
            if !last.is_a?(Hash) || last.key?(next_key)
              last = {} #: Hash[Symbol, untyped]
              list << last
            end
            assign(last, next_key, rest[1..-1] || [], value)
          end
        else
          hash = container[name]
          unless hash.is_a?(Hash)
            hash = {} #: Hash[Symbol, untyped]
            container[name] = hash
          end
          assign(hash, part.to_sym, rest, value)
        end
      end
    end
  end
end
