module Funicular
  module VDOM
    # HTMLSerializer is a string-emitting counterpart of VDOM::Renderer.
    # While Renderer builds a live DOM tree via JS (createElement/appendChild),
    # HTMLSerializer walks the same VNode tree and produces an HTML string.
    #
    # It is pure Ruby with no JS dependency, so it runs under both mruby
    # (in the browser, if ever needed) and CRuby (on the Rails server for SSR).
    #
    # Event handler props (on*) are intentionally skipped: they are Procs that
    # cannot be serialized. They are re-bound on the client during hydration.
    class HTMLSerializer
      # Elements that have no closing tag and no children.
      VOID_ELEMENTS = %w[
        area base br col embed hr img input link meta param source track wbr
      ]

      # Props that must never be emitted as HTML attributes.
      SKIP_PROPS = %i[ref key stop_propagation]

      RAW_TEXT_ELEMENTS = %w[textarea title style]

      # The HTML parser drops one newline right after the start tag of these
      # elements. Emit an extra newline so the text node the client VDOM
      # expects survives parsing with its content intact.
      NEWLINE_STRIPPING_ELEMENTS = %w[pre textarea listing]

      def self.serialize(vnode, runtime = nil)
        new(runtime).render(vnode)
      end

      def initialize(runtime = nil)
        @runtime = runtime
      end

      def render(vnode)
        case vnode&.type
        when :element
          # @type var vnode: Funicular::VDOM::Element
          render_element(vnode)
        when :text
          # @type var vnode: Funicular::VDOM::Text
          render_text(vnode)
        when :component
          # @type var vnode: Funicular::VDOM::Component
          render_component(vnode)
        when nil
          ""
        else
          raise "Unknown vnode type: #{vnode&.type}"
        end
      end

      private

      def render_element(element)
        tag = element.tag
        attrs = serialize_props(element.props)

        lower = tag.downcase
        if VOID_ELEMENTS.include?(lower)
          "<#{tag}#{attrs}>"
        else
          inner = render_children(element.children, !RAW_TEXT_ELEMENTS.include?(lower))
          inner = "\n#{inner}" if NEWLINE_STRIPPING_ELEMENTS.include?(lower) && inner.start_with?("\n")
          "<#{tag}#{attrs}>#{inner}</#{tag}>"
        end
      end

      # Element#children is flattened by normalize_children, so nested arrays
      # need no handling here.
      def render_children(children, marks)
        previous_text = false
        children.map do |child|
          text = VDOM.text(child)
          html = if text
            escape_html(text)
          elsif child.is_a?(VNode)
            render(child)
          else
            ''
          end
          html = "<!---->#{html}" if marks && text && (text.empty? || previous_text)
          previous_text = !text.to_s.empty?
          html
        end.join
      end

      def render_text(text)
        escape_html(text.content)
      end

      def render_component(component_vnode)
        instance = component_vnode.component_class.new(component_vnode.props)
        instance.runtime = component_vnode.runtime || @runtime || Funicular::Runtime.new
        instance.children = component_vnode.children
        component_vnode.instance = instance
        return render_error_boundary(instance) if instance.is_a?(Funicular::ErrorBoundary)

        begin
          render(instance.build_vdom)
        rescue => e
          # The innermost component names the place, for the boundary
          # that takes the exception.
          unless @raised_error.equal?(e)
            @raised_error = e
            @raised_vnode = component_vnode
          end
          raise e
        end
      end

      # An ErrorBoundary works here as in the browser: an exception of a
      # component in its block gives the HTML of the fallback, and the
      # other parts of the page are in the result. The exception goes to
      # the standard error (the log of the server). With no boundary
      # around it, an exception goes to the caller as before.
      def render_error_boundary(boundary)
        render(boundary.build_vdom)
      rescue => e
        vnode = @raised_error.equal?(e) ? @raised_vnode : nil
        raised_class = vnode ? vnode.component_class : boundary.class
        Funicular.report_component_error(raised_class, "render", e)
        boundary.catch_error(e, { component_class: raised_class.to_s, props: vnode ? vnode.props : {} })
        # An exception of the fallback goes on, to a boundary around
        # this one or to the caller.
        render(boundary.build_vdom)
      end

      def serialize_props(props)
        parts = [] #: Array[String]
        props.each do |key, value|
          key_str = key.to_s
          normalized_key = key_str.downcase
          next if SKIP_PROPS.include?(key) || SKIP_PROPS.include?(normalized_key.to_sym)
          # Event handlers are bound on the client, never serialized.
          next if VDOM.blocked_attribute?(normalized_key, value)

          if BOOLEAN_ATTRIBUTES.include?(normalized_key)
            # Boolean attributes are absent when false/nil, otherwise present.
            next if value.nil? || value.to_s == "false"
            parts << " #{key_str}=\"#{key_str}\""
          else
            parts << " #{key_str}=\"#{escape_attr(value.to_s)}\""
          end
        end
        parts.join
      end

      # Minimal HTML escaping that works the same under mruby and CRuby.
      # Avoids any dependency on CGI/ERB::Util.
      def escape_html(str)
        str.to_s
           .gsub("&", "&amp;")
           .gsub("<", "&lt;")
           .gsub(">", "&gt;")
      end

      def escape_attr(str)
        escape_html(str).gsub('"', "&quot;")
      end
    end
  end
end
