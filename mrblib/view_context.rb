module Funicular
  class ViewContext
    HTML_TAGS = Funicular::Tags::HTML_TAGS

    def initialize(component)
      @component = component
    end

    def tag(name, props = {}, &block)
      build_element(name, props, nil, nil, &block) # steep:ignore BlockTypeMismatch
    end

    # An element of SVG. The block takes the builder that makes the
    # elements in it; the builder passes itself for its own elements.
    def svg_tag(name, props = {}, builder = nil, &block)
      build_element(name, props, :svg, builder || SvgBuilder.new(self), &block)
    end

    HTML_TAGS.each do |tag_name|
      define_method(tag_name) do |props = {}, &block|
        tag(tag_name, props, &block) # steep:ignore
      end
    end

    def component(component_class, props = {}, &block)
      unless component_class.is_a?(Class) && component_class.ancestors.include?(Funicular::Component)
        raise "h.component expects a Funicular::Component class"
      end

      children = if block
        capture(&block) # steep:ignore BlockTypeMismatch
      else
        [] #: Array[Funicular::VDOM::child_t]
      end
      vnode = VDOM::Component.new(component_class, props, children)
      vnode.runtime = @component.runtime
      add_child(vnode)
      vnode
    end

    def form_for(model_key, options = {}, &block)
      @component.build_form_for(self, model_key, options, &block)
    end

    def suspense(name, fallback:, error: nil, &block)
      @component.render_suspense(name, fallback: fallback, error: error, &block)
    end

    def link_to(path, **options, &block)
      @component.build_link_to(self, path, **options, &block)
    end

    def button_to(path, method: :post, **options, &block)
      @component.build_button_to(self, path, method: method, **options, &block)
    end

    # block_arg: what the block takes (the builder of an SVG element).
    def capture(block_arg = nil, &block)
      children = [] #: Array[Funicular::VDOM::child_t]
      previous = @component.current_children
      @component.current_children = children
      result = block_arg ? block.call(block_arg) : block.call
      @component.current_children = previous

      # A block that made no element gives its value as the children:
      # span { "text" }, td { count }, div { children }. Only what
      # child_from_value takes is a child. The Array an `each` returns,
      # true, a Symbol and a Hash are the value of a block by accident,
      # and they are not drawn.
      if children.empty? && !result.equal?(children)
        if result.is_a?(Array)
          result.each do |item|
            child = child_from_value(item)
            children << child if child
          end
        else
          child = child_from_value(result)
          children << child if child
        end
      elsif result.is_a?(String) && !children.empty?
        warn_dropped_text(result)
      end
      children
    ensure
      @component.current_children = previous
    end

    def add_child(child)
      @component.add_child_from_view(child)
    end

    # A text node at this place of a block, for text beside an element:
    #
    #   p do
    #     strong { "Note" }
    #     text_node " read this first"
    #   end
    #
    # The value of a block is its text only when the block makes no
    # element and no text node.
    def text_node(value)
      node = VDOM::Text.new(value.to_s)
      add_child(node)
      node
    end

    # The component classes that warn_dropped_text told about.
    DROPPED_TEXT_WARNED = {} #: Hash[Class, bool]

    private

    # A block that made an element and then gives a String: the String
    # is not drawn. Development only, once for each component class; the
    # message goes out with puts, which reaches the browser console.
    def warn_dropped_text(text)
      return unless Funicular.env.development?
      klass = @component.class
      return if DROPPED_TEXT_WARNED[klass]
      DROPPED_TEXT_WARNED[klass] = true
      puts "[Funicular] #{klass}: the block of a tag made an element, so its value " \
           "#{text.inspect} is not drawn. Use text_node #{text.inspect} to put text beside an element."
    end

    # The child that a block value stands for, or nil when it is not one.
    # A String, a number, a VNode and a component class are children.
    def child_from_value(value)
      case value
      when String
        value
      when Integer, Float, VDOM::VNode
        @component.normalize_vnode_for_view(value)
      when Class
        if value.ancestors.include?(Funicular::Component)
          @component.normalize_vnode_for_view(value)
        end
      end
    end

    def build_element(tag_name, props = {}, namespace = nil, block_arg = nil, &block)
      name = tag_name.to_s
      if namespace.nil? && name == "svg"
        raise ArgumentError,
          "tag(:svg) makes an HTML element, and a browser does not draw it. " \
          "Use svg(props) { |s| ... } and make the elements in it from s (s.rect, s.g)."
      end
      children = if block
        capture(block_arg, &block)
      else
        [] #: Array[Funicular::VDOM::child_t]
      end
      normalized_props = normalize_props(props || {})
      element = VDOM::Element.new(name, normalized_props, children, namespace)
      add_child(element)
      element
    end

    def normalize_props(props)
      normalized = {} #: Hash[Symbol, untyped]
      props.each do |key, value|
        normalized[key] = key == :class && value.is_a?(StyleValue) ? value.to_s : value
      end
      normalized
    end
  end

  # What the block of svg and svg_tag takes. Every method name is the tag
  # name of an SVG element:
  #
  #   svg(viewBox: "0 0 100 50") do |s|
  #     s.rect(x: 0, y: 0, width: 10, height: 20)
  #     s.g { s.text(x: 0, y: 10) { "label" } }
  #   end
  #
  # The names stay off the component, so text, line and path do not
  # collide with the methods of an application. The builder holds no
  # list of names: SVG has many elements, and a browser ignores an
  # unknown one.
  class SvgBuilder
    def initialize(view)
      @view = view
    end

    # For a tag name that is also a method of every object (s.tag(:method)).
    def tag(name, props = {}, &block)
      @view.svg_tag(name, props, self, &block)
    end

    def method_missing(name, props = {}, &block)
      unless props.is_a?(Hash)
        raise ArgumentError,
          "s.#{name}() expects an attributes Hash, got #{props.class}. " \
          "Put the text in the block: s.#{name}(x: 0) { \"...\" }"
      end
      @view.svg_tag(name, props, self, &block)
    end

    def respond_to_missing?(name, include_private = false)
      true
    end
  end
end
