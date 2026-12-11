class ViewContextTest < Picotest::Test
  def test_state_styles_and_resources_are_reachable_alongside_tags
    klass = Class.new(Funicular::Component) do
      styles { |css| css.define :hash, "hash-class" }

      use_suspense :data, ->(resolve, _reject) { resolve.call("loaded") }

      def initialize_state
        { class: "state-class", hash: "state-hash" }
      end

      def render
        data(class: styles[:hash]) do
          "#{state[:class]} #{state[:hash]} #{resources[:data]}"
        end
      end
    end

    component = klass.new
    component.instance_variable_get(:@suspense_data)[:data] = "loaded"
    component.instance_variable_get(:@suspense_states)[:data] = :resolved

    vnode = component.build_vdom

    assert_equal("data", vnode.tag)
    assert_equal("hash-class", vnode.props[:class])
    assert_equal(["state-class state-hash loaded"], vnode.children)
  end

  def test_component_children_are_vdom_children_not_props
    child = Class.new(Funicular::Component) do
      def render
        div { children }
      end
    end

    parent = Class.new(Funicular::Component) do
      define_method(:render) do
        component(child, title: "x") do
          span { "inside" }
        end
      end
    end

    vnode = parent.new.build_vdom

    assert_equal(Funicular::VDOM::Component, vnode.class)
    assert_equal({ title: "x" }, vnode.props)
    assert_equal(false, vnode.props.key?(:children_block))
    assert_equal(1, vnode.children.length)
    assert_equal("span", vnode.children.first.tag)
  end

  def test_route_helpers_are_runtime_scoped
    router_a = Funicular::Router.new(nil)
    router_b = Funicular::Router.new(nil)
    router_a.get("/users/:id", to: Class.new(Funicular::Component), as: "user")
    router_b.get("/accounts/:id", to: Class.new(Funicular::Component), as: "user")

    component_a = Class.new(Funicular::Component).new
    component_b = Class.new(Funicular::Component).new
    component_a.runtime = Funicular::Runtime.new(router_a)
    component_b.runtime = Funicular::Runtime.new(router_b)

    assert_equal("/users/7", component_a.routes.user_path(7))
    assert_equal("/accounts/7", component_b.routes.user_path(7))
  end

  def test_link_to_get_uses_router_navigation
    klass = Class.new(Funicular::Component) do
      attr_reader :clicked

      def render
        link_to("/posts") { "Posts" }
      end

      def handle_link_click(path)
        @clicked = path
      end
    end

    component = klass.new
    vnode = component.build_vdom
    vnode.props[:onclick].call(FakeEvent.new)

    assert_equal("/posts", component.clicked)
    assert_equal(false, vnode.props.key?(:method))
  end

  def test_link_to_non_get_uses_http_action
    klass = Class.new(Funicular::Component) do
      attr_reader :action

      def render
        link_to("/messages/1", method: :delete) { "Delete" }
      end

      def handle_link_with_method(path, method)
        @action = [path, method]
      end
    end

    component = klass.new
    vnode = component.build_vdom
    vnode.props[:onclick].call(FakeEvent.new)

    assert_equal(["/messages/1", :delete], component.action)
    assert_equal(false, vnode.props.key?(:method))
  end

  # What the block of a tag gives, when the block makes no element.
  def children_of_block(&block)
    klass = Class.new(Funicular::Component) do
      define_method(:render) do
        div(&block)
      end
    end
    klass.new.build_vdom.children
  end

  def child_texts(children)
    children.map { |child| child.is_a?(String) ? child : child.content }
  end

  def test_a_string_or_a_number_from_a_block_is_text
    assert_equal(["text"], child_texts(children_of_block { "text" }))
    assert_equal(["3"], child_texts(children_of_block { 3 }))
    assert_equal(["1.5"], child_texts(children_of_block { 1.5 }))
  end

  def test_the_array_of_an_each_that_made_no_element_is_not_drawn
    rows = [{ id: 1 }, { id: 2 }]
    children = children_of_block do
      rows.each { |row| nil }
    end

    assert_equal([], children)
  end

  def test_a_value_that_is_no_text_is_not_drawn
    assert_equal([], children_of_block { true })
    assert_equal([], children_of_block { :done })
    assert_equal([], children_of_block { { id: 1 } })
    assert_equal([], children_of_block { Object.new })
    assert_equal([], children_of_block { nil })
    assert_equal([], children_of_block { false })
    assert_equal([], children_of_block { String })
  end

  def test_an_array_from_a_block_gives_its_strings_numbers_and_vnodes
    node = Funicular::VDOM::Element.new("b", {}, [])
    children = children_of_block { ["a", 2, node, :skip, { id: 1 }, nil] }

    assert_equal(3, children.length)
    assert_equal("a", children[0])
    assert_equal("2", children[1].content)
    assert_equal(true, children[2].equal?(node))
  end

  def test_a_component_class_from_a_block_is_a_component
    inner = Class.new(Funicular::Component) do
      def render
        span { "inner" }
      end
    end
    children = children_of_block { inner }

    assert_equal(1, children.length)
    assert_equal(Funicular::VDOM::Component, children[0].class)
  end

  def test_text_node_puts_text_beside_an_element
    klass = Class.new(Funicular::Component) do
      def render
        p do
          text_node "before "
          strong { "Note" }
          text_node " after "
          text_node 3
        end
      end
    end

    children = klass.new.build_vdom.children

    assert_equal(4, children.length)
    assert_equal("before ", children[0].content)
    assert_equal("strong", children[1].tag)
    assert_equal(" after ", children[2].content)
    assert_equal("3", children[3].content)
  end

  def test_text_node_alone_is_the_text_of_the_block
    klass = Class.new(Funicular::Component) do
      def render
        span { text_node "only" }
      end
    end

    children = klass.new.build_vdom.children

    assert_equal(1, children.length)
    assert_equal("only", children[0].content)
  end

  def test_text_node_outside_render_raises
    component = Class.new(Funicular::Component).new

    assert_raise(Funicular::RenderContextError) { component.text_node("x") }
  end

  def test_a_method_named_text_node_collides_with_the_dsl
    assert_raise(Funicular::DSLCollisionError) do
      Class.new(Funicular::Component) do
        def text_node(value); end
      end
    end
  end

  # A String after an element is not drawn; development tells about it.
  def dropped_text_component
    Class.new(Funicular::Component) do
      def render
        div do
          span { "a" }
          "tail"
        end
      end
    end
  end

  def test_a_string_after_an_element_is_not_drawn_and_development_tells
    previous = Funicular.env.to_s
    Funicular.env = "development"
    klass = dropped_text_component

    children = klass.new.build_vdom.children

    assert_equal(1, children.length)
    assert_equal("span", children[0].tag)
    assert_equal(true, Funicular::ViewContext::DROPPED_TEXT_WARNED[klass])
  ensure
    Funicular.env = previous
  end

  def test_production_does_not_tell_about_a_dropped_string
    previous = Funicular.env.to_s
    Funicular.env = "production"
    klass = dropped_text_component

    klass.new.build_vdom

    assert_equal(false, Funicular::ViewContext::DROPPED_TEXT_WARNED.key?(klass))
  ensure
    Funicular.env = previous
  end

  class FakeEvent
    def preventDefault; end
  end
end
