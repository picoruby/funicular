module Funicular
  module VDOM
    BOOLEAN_ATTRIBUTES = %w[
      disabled checked selected readonly required autofocus multiple
    ]

    URL_ATTRIBUTES = %w[href src action formaction data poster xlink:href]

    # VDOM input is normally authored by application code, but props and tags
    # can also be assembled from hashes. Validate names before either the DOM
    # renderer or the SSR serializer sees them so an attacker-controlled key
    # cannot become HTML syntax.
    SCRIPTING_ELEMENTS = %w[script]

    # A browser draws an SVG element only when the element is in this
    # namespace. An HTML parser gives the namespace by itself; code that
    # makes the element must name it (createElementNS).
    SVG_NAMESPACE = "http://www.w3.org/2000/svg"

    # One step of a DOM update, as the Differ computes it and the Patcher
    # applies it. A Data: every member is one method, which the type
    # inference and the AOT compiler read as a typed slot, and two patches
    # with the same members are ==. `op` names the step; a member the step
    # does not use is nil, or NONE for a list.
    #   :replace            node (the new one), old
    #   :remove             node (the old one); index (its old position) under :keyed_children
    #   :text               content
    #   :props              props (the changed attributes; a nil value removes one)
    #   :child              index, patches (the child's own)
    #   :keep               index (the old position), new_index, patches (the child's own)
    #   :insert             new_index, node
    #   :keyed_children     ops (:keep and :insert), removes (:remove with index)
    #   :update_and_rebind  instance, patches (the internal ones), vdom (the new internal VDOM)
    class Patch < Data.define(:op, :node, :old, :content, :props, :index, :new_index,
                              :patches, :ops, :removes, :instance, :vdom)
      NONE = [] #: Array[Patch]
      NONE.freeze

      def self.replace(node, old)
        new(:replace, node, old, nil, nil, nil, nil, NONE, NONE, NONE, nil, nil)
      end

      def self.remove(node, index = nil)
        new(:remove, node, nil, nil, nil, index, nil, NONE, NONE, NONE, nil, nil)
      end

      def self.text(content)
        new(:text, nil, nil, content, nil, nil, nil, NONE, NONE, NONE, nil, nil)
      end

      def self.props(props)
        new(:props, nil, nil, nil, props, nil, nil, NONE, NONE, NONE, nil, nil)
      end

      def self.child(index, patches)
        new(:child, nil, nil, nil, nil, index, nil, patches, NONE, NONE, nil, nil)
      end

      def self.keep(index, new_index, patches)
        new(:keep, nil, nil, nil, nil, index, new_index, patches, NONE, NONE, nil, nil)
      end

      def self.insert(new_index, node)
        new(:insert, node, nil, nil, nil, nil, new_index, NONE, NONE, NONE, nil, nil)
      end

      def self.keyed_children(ops, removes)
        new(:keyed_children, nil, nil, nil, nil, nil, nil, NONE, ops, removes, nil, nil)
      end

      def self.update_and_rebind(instance, patches, vdom)
        new(:update_and_rebind, nil, nil, nil, nil, nil, nil, patches, NONE, NONE, instance, vdom)
      end
    end

    def self.valid_tag_name?(name)
      str = name.to_s
      return false if str.empty?

      index = 0
      str.each_byte do |byte|
        alpha = (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122)
        digit = byte >= 48 && byte <= 57
        return false unless alpha || (index > 0 && (digit || byte == 45))
        index += 1
      end
      true
    end

    def self.valid_attribute_name?(name)
      str = name.to_s
      return false if str.empty?

      str.each_byte do |byte|
        alpha = (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122)
        digit = byte >= 48 && byte <= 57
        punctuation = byte == 45 || byte == 46 || byte == 58 || byte == 95
        return false unless alpha || digit || punctuation
      end
      true
    end

    def self.text(child)
      return child if child.is_a?(String)
      child.content.to_s if child.is_a?(Text)
    end

    def self.child_nodes(element)
      nodes = element[:childNodes]
      nodes.is_a?(JS::Object) ? nodes.to_a : [] #: Array[untyped]
    end

    def self.event_attribute?(name)
      name.to_s.downcase.start_with?('on')
    end

    def self.unsafe_url?(name, value)
      return false unless URL_ATTRIBUTES.include?(name.to_s.downcase)

      # Browsers discard ASCII tabs and newlines while parsing URLs, so test
      # the same canonical form rather than only a literal "javascript:".
      raw = value.to_s
      start = 0
      start += 1 while (byte = raw.getbyte(start)) && byte <= 32

      normalized = (raw[start..-1] || "")
                        .gsub("\t", "")
                        .gsub("\n", "")
                        .gsub("\r", "")
                        .gsub("\f", "")
                        .strip
                        .downcase
      normalized.start_with?('javascript:') || normalized.start_with?('vbscript:')
    end

    # A prop that tells Funicular how to bind the element and is not an
    # HTML attribute. stop_propagation: see Component#bind_events.
    def self.behavior_prop?(name)
      name.to_s == "stop_propagation"
    end

    def self.blocked_attribute?(name, value)
      normalized_name = name.to_s.downcase
      event_attribute?(normalized_name) ||
        normalized_name == 'srcdoc' ||
        unsafe_url?(normalized_name, value)
    end

    class VNode
      attr_reader :type, :key

      def initialize(type)
        @type = type
      end
    end

    class Element < VNode
      attr_reader :tag, :props, :children

      # nil for an HTML element, :svg for an element of SVG. The svg and
      # svg_tag helpers set it; the Renderer and the Patcher read it.
      attr_reader :namespace

      def initialize(tag, props = {}, children = [], namespace = nil)
        super(:element)
        @tag = tag.to_s
        @namespace = namespace
        unless VDOM.valid_tag_name?(@tag)
          raise ArgumentError, "Invalid VDOM tag name: #{@tag.inspect}"
        end
        if SCRIPTING_ELEMENTS.include?(@tag.downcase)
          raise ArgumentError, "Unsafe VDOM tag: #{@tag.inspect}"
        end

        @key = props.delete(:key)
        @props = props || {}
        @props.each_key do |name|
          unless VDOM.valid_attribute_name?(name)
            raise ArgumentError, "Invalid VDOM attribute name: #{name.inspect}"
          end
        end
        @children = normalize_children(children || [])
        check_svg_children if namespace == :svg && @tag != "foreignObject"
      end

      def ==(other)
        return false unless other.is_a?(Element)
        @tag == other.tag && @namespace == other.namespace &&
          @props == other.props && @children == other.children
      end

      private

      # An HTML element directly in an SVG element is never drawn. The
      # usual cause is a tag helper in the block of svg: tag(:rect) in
      # place of s.rect. Only a foreignObject takes HTML children.
      def check_svg_children
        i = 0
        while i < @children.length
          child = @children[i]
          i += 1
          if child.is_a?(Element) && child.namespace.nil?
            raise ArgumentError,
              "<#{child.tag}> in <#{@tag}> is an HTML element, and a browser does not draw it. " \
              "Make it from the builder of the svg block (s.#{child.tag}), " \
              "or put HTML in s.foreignObject."
          end
        end
      end

      def normalize_children(children)
        result = [] #: Array[child_t]
        children.each do |child|
          case child
          when VNode
            result << child
          when String
            result << child
          when Array
            # Flatten arrays (typically from .each or .map return values)
            # Recursively normalize nested arrays
            # @type var child: Array[Funicular::VDOM::child_t]
            result.concat(normalize_children(child))
          when nil, false
            result << ''
          else
            # Convert other types to strings
            result << child.to_s
          end
        end
        result
      end
    end

    class Text < VNode
      attr_reader :content

      def initialize(content)
        super(:text)
        @content = content.to_s
      end

      def ==(other)
        return false unless other.is_a?(Text)
        @content == other.content
      end
    end

    class Component < VNode
      attr_reader :component_class, :props, :children
      attr_accessor :instance, :runtime

      def initialize(component_class, props = {}, children = [])
        super(:component)
        @component_class = component_class
        @key = props.delete(:key)
        @props = props
        @children = children || []
        @instance = nil
        @runtime = nil
      end

      def ==(other)
        return false unless other.is_a?(Component)
        @component_class == other.component_class && @props == other.props && @children == other.children
      end
    end

    class Renderer
      # outer_boundary: the ErrorBoundary around the place this renderer
      # draws into, when the boundary itself is not drawn in this pass (a
      # patch inside the boundary). The new components get it as their
      # boundary. It is not on the stack: its DOM is in the document, so
      # it shows its fallback there (ErrorBoundary#show_error), not as
      # the result of this pass.
      def initialize(doc = nil, runtime = nil, outer_boundary = nil)
        @doc = doc || JS.document
        @runtime = runtime
        @outer_boundary = outer_boundary
        @error_boundary_stack = []
      end

      def render(vnode, parent = nil)
        case vnode&.type
        when :element
          # @type var vnode: Funicular::VDOM::Element
          render_element(vnode, parent)
        when :text
          # @type var vnode: Funicular::VDOM::Text
          render_text(vnode, parent)
        when :component
          # @type var vnode: Funicular::VDOM::Component
          render_component(vnode, parent)
        else
          raise "Unknown vnode type: #{vnode&.type}"
        end
      end

      private

      # Find the nearest error boundary instance on the stack
      def current_error_boundary
        @error_boundary_stack.last
      end

      def render_element(element, parent)
        dom_node = if element.namespace == :svg
          @doc.createElementNS(SVG_NAMESPACE, element.tag)
        else
          @doc.createElement(element.tag)
        end

        # while loops, not each: a block inside a block keeps the method
        # off the AOT compiler, and the children loop nests one
        props = element.props
        keys = props.keys
        ki = 0
        while ki < keys.length
          key = keys[ki]
          value = props[key]
          ki += 1
          key_str = key.to_s
          normalized_key = key_str.downcase
          if VDOM.event_attribute?(normalized_key)
            # Event handlers are handled by Funicular::Component and should not be set as attributes.
            # warn "Funicular: Attempted to set event handler '#{key_str}' as an attribute. This will be ignored."
          elsif VDOM.behavior_prop?(key_str)
            # Read by Funicular::Component#bind_events; not an attribute.
          elsif VDOM.blocked_attribute?(normalized_key, value)
            # Prevent active HTML content and unsafe URL schemes.
            puts "[WARN] Funicular: Blocked potentially malicious value for attribute '#{key_str}'."
          elsif BOOLEAN_ATTRIBUTES.include?(normalized_key)
            # Handle boolean attributes
            if value.nil? || value.to_s == "false"
              # Do not set attribute (leave it absent)
              dom_node[key_str] = false
            else
              dom_node.setAttribute(key_str, key_str)
              dom_node[key_str] = true
            end
          else
            # Attribute
            dom_node.setAttribute(key_str, value.to_s)
          end
        end

        children = element.children
        chi = 0
        while chi < children.length
          child = children[chi]
          chi += 1
          if child.is_a?(VNode)
            child_dom = render(child)
            dom_node.appendChild(child_dom)
          elsif child.is_a?(String)
            text_node = @doc.createTextNode(child)
            dom_node.appendChild(text_node)
          elsif child.is_a?(Array)
            cj = 0
            while cj < child.length
              c = child[cj]
              cj += 1
              if c.is_a?(VNode)
                child_dom = render(c)
                dom_node.appendChild(child_dom)
              elsif c.is_a?(String)
                text_node = @doc.createTextNode(c)
                dom_node.appendChild(text_node)
              end
            end
          end
        end

        parent.appendChild(dom_node) if parent

        dom_node
      end

      def render_text(text, parent)
        dom_node = @doc.createTextNode(text.content)
        parent.appendChild(dom_node) if parent
        dom_node
      end

      def render_component(component_vnode, parent)
        instance = component_vnode.component_class.new(component_vnode.props)
        instance.runtime = component_vnode.runtime || @runtime || Funicular::Runtime.new
        instance.children = component_vnode.children
        instance.error_boundary = current_error_boundary || @outer_boundary
        component_vnode.instance = instance

        is_error_boundary = instance.is_a?(Funicular::ErrorBoundary)

        # Push error boundary to stack if this component is one
        @error_boundary_stack.push(instance) if instance.is_a?(Funicular::ErrorBoundary)

        begin
          component_vdom = instance.build_vdom
          dom_node = render(component_vdom, parent)

          # Check if this ErrorBoundary caught an error during child rendering
          # If so, its @vdom was already set to fallback in the rescue block
          error_was_caught = instance.is_a?(Funicular::ErrorBoundary) && instance.error_caught_during_render

          if error_was_caught
            # ErrorBoundary caught an error - use the fallback vdom/dom that were set in rescue
            # Note: The div.error-boundary-content created during initial render
            # will be orphaned, but that's acceptable as it's not attached to the DOM
            fallback_vdom = instance.vdom
            fallback_dom = instance.dom_element

            # Bind events on the fallback DOM
            instance.bind_events(fallback_dom, fallback_vdom)
            instance.collect_refs(fallback_dom, fallback_vdom)

            # Return the fallback DOM
            fallback_dom
          else
            # Normal case - store VDOM and DOM element
            instance.vdom = component_vdom
            instance.dom_element = dom_node
            instance.bind_events(dom_node, component_vdom)
            instance.collect_refs(dom_node, component_vdom)
            dom_node
          end
        rescue => e
          # Pop error boundary from stack before handling
          @error_boundary_stack.pop if is_error_boundary

          # Try to find an error boundary to handle this error
          boundary = current_error_boundary
          if boundary && !is_error_boundary
            error_info = {
              component_class: component_vnode.component_class.to_s,
              props: component_vnode.props
            }

            # The console has the exception also when a boundary takes it.
            Funicular.report_component_error(component_vnode.component_class, "render", e)

            # Let the error boundary handle the error
            boundary.catch_error(e, error_info)

            # Re-render the error boundary with fallback UI
            boundary_vdom = boundary.build_vdom
            fallback_dom = render(boundary_vdom, nil)

            # Update boundary's internal state
            boundary.vdom = boundary_vdom
            boundary.dom_element = fallback_dom
            boundary.mounted = true
            boundary.bind_events(fallback_dom, boundary_vdom)

            fallback_dom
          else
            # No error boundary in this pass, let it propagate. The patch
            # that made this component hands it to the boundary around
            # the component, when there is one.
            Funicular.report_component_error(component_vnode.component_class, "render", e)
            Funicular.note_error_boundary(e, instance.error_boundary) unless Funicular.error_boundary_of(e)
            raise e
          end
        ensure
          # Pop error boundary from stack after successful render
          @error_boundary_stack.pop if is_error_boundary && @error_boundary_stack.last == instance
        end
      end
    end

    def self.create_element(tag, props = {}, *children)
      Element.new(tag, props, children.flatten)
    end

    def self.create_text(content)
      Text.new(content)
    end

    def self.render(vnode, container)
      renderer = Renderer.new
      container.innerHTML = ''
      renderer.render(vnode, container)
    end

    def self.diff(old_vnode, new_vnode)
      Differ.diff(old_vnode, new_vnode)
    end

    def self.patch(element, patches)
      patcher = Patcher.new
      patcher.apply(element, patches)
    end
  end
end
