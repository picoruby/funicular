# frozen_string_literal: true

require "test_helper"

# Bareword component DSL (0.4.0), CRuby/SSR side. Twin of test/dsl_test.rb;
# the attr_accessor case differs by VM: CRuby fires method_added for attr_*
# so the collision surfaces at class-definition time, while mruby relies on
# the mount-time sweep.
class DSLTest < Minitest::Test
  def setup
    Funicular::SSR::Runtime.load_framework!
  end

  def test_bareword_render_builds_nested_tree
    klass = Class.new(Funicular::Component) do
      def initialize_state
        { items: ["a", "b"] }
      end

      def render
        div(class: "list") do
          h1 { "title" }
          ul do
            state[:items].each_with_index do |item, i|
              li(key: i) { item }
            end
          end
        end
      end
    end

    vnode = klass.new.build_vdom

    assert_equal "div", vnode.tag
    assert_equal ["h1", "ul"], vnode.children.map(&:tag)
    assert_equal 2, vnode.children[1].children.size
  end

  # The server writes the SVG as text; the HTML parser of the browser
  # gives the namespace.
  def test_svg_block_serializes_as_plain_markup
    klass = Class.new(Funicular::Component) do
      def render
        div do
          svg(viewBox: "0 0 10 10") do |s|
            s.g(class: "bars") do
              s.rect(x: 1, height: 5)
              s.text(x: 0) { "label" }
            end
            s.foreignObject(width: 5) { span { "html" } }
          end
        end
      end
    end

    # The root takes a data-component attribute in development: look at
    # the <svg> in it.
    vnode = klass.new.build_vdom.children[0]

    assert_equal :svg, vnode.namespace
    assert_equal [:svg, :svg], vnode.children.map(&:namespace)
    assert_nil vnode.children[1].children[0].namespace
    assert_equal(
      '<svg viewBox="0 0 10 10"><g class="bars"><rect x="1" height="5"></rect>' \
      '<text x="0">label</text></g>' \
      '<foreignObject width="5"><span>html</span></foreignObject></svg>',
      Funicular::VDOM::HTMLSerializer.serialize(vnode)
    )
  end

  def test_tag_svg_raises
    klass = Class.new(Funicular::Component) do
      def render
        tag(:svg) { "x" }
      end
    end

    error = assert_raises(ArgumentError) { klass.new.build_vdom }
    assert_includes error.message, "svg(props) { |s| ... }"
  end

  def test_defining_reserved_tag_name_raises_at_class_definition
    assert_raises(Funicular::DSLCollisionError) do
      Class.new(Funicular::Component) do
        def label
        end
      end
    end
  end

  def test_attr_accessor_collision_raises_at_class_definition_on_cruby
    # CRuby fires method_added for attr_*, so this is caught immediately
    # (on mruby the mount-time sweep catches it instead).
    assert_raises(Funicular::DSLCollisionError) do
      Class.new(Funicular::Component) do
        attr_accessor :label
      end
    end
  end

  def test_included_module_collision_is_caught_at_first_build
    mod = Module.new do
      def select
      end
    end
    klass = Class.new(Funicular::Component) do
      def render
        div { "x" }
      end
    end
    klass.include(mod)

    assert_raises(Funicular::DSLCollisionError) { klass.new.build_vdom }
  end

  def test_allow_dsl_override_restores_user_method_and_tag_escape_hatch
    klass = Class.new(Funicular::Component) do
      allow_dsl_override :label

      def label
        "custom"
      end

      def render
        div { tag(:label) { label } }
      end
    end

    vnode = klass.new.build_vdom

    assert_equal "label", vnode.children.first.tag
    assert_equal ["custom"], vnode.children.first.children
  end

  def test_render_with_parameter_raises_migration_error
    klass = Class.new(Funicular::Component) do
      def render(h)
        h
      end
    end

    error = assert_raises(Funicular::DSLCollisionError) { klass.new.build_vdom }
    assert_match(/must not take parameters/, error.message)
  end

  def test_p_with_non_hash_raises_with_hint
    klass = Class.new(Funicular::Component) do
      def render
        div { p "debug me" }
      end
    end

    error = assert_raises(ArgumentError) { klass.new.build_vdom }
    assert_match(/puts x.inspect/, error.message)
  end

  def test_p_with_hash_builds_paragraph
    klass = Class.new(Funicular::Component) do
      def render
        p(class: "para") { "text" }
      end
    end

    vnode = klass.new.build_vdom

    assert_equal "p", vnode.tag
    assert_equal ["text"], vnode.children
  end

  def test_tag_outside_render_raises
    klass = Class.new(Funicular::Component) do
      def render
        div { "x" }
      end
    end
    component = klass.new
    component.build_vdom

    assert_raises(Funicular::RenderContextError) { component.div { "outside" } }
  end

  def test_bareword_styles_definition_and_method_access
    klass = Class.new(Funicular::Component) do
      styles do
        shell "app-shell"
        display "display-class"
        button base: "btn", variants: { primary: "btn--primary" }, active: "btn--on"
      end

      def render
        div(class: styles.shell) do
          span(class: styles.display) { "d" }
          button(class: styles.button(:primary)) { "b" }
          a(class: styles[:button, true] | "extra") { "x" }
        end
      end
    end

    vnode = klass.new.build_vdom

    assert_equal "app-shell", vnode.props[:class]
    # :display would resolve to Object#display on an Object-based accessor;
    # the BasicObject accessor keeps it a plain style name under CRuby SSR,
    # matching the mruby client.
    assert_equal "display-class", vnode.children[0].props[:class]
    assert_equal "btn btn--primary", vnode.children[1].props[:class]
    assert_equal "btn btn--on extra", vnode.children[2].props[:class]
  end

  def test_style_value_behaves_like_the_string_it_wraps
    klass = Class.new(Funicular::Component) do
      styles do
        field "field-base"
      end

      def render
        div(class: styles.field + " col-span-2") { "x" }
      end
    end

    vnode = klass.new.build_vdom
    assert_equal "field-base col-span-2", vnode.props[:class]

    value = klass.new.styles.field
    combined = value + "!"
    assert_kind_of Funicular::StyleValue, combined
    assert_equal "field-base!", combined.to_s
    assert_equal "field-basefield-base", (value + value).to_s
    # Like String#+: non-String operands raise instead of being to_s-ed.
    assert_raises(TypeError) { value + 123 }
    # No to_str on purpose: the mruby client's String#+ never coerces,
    # so CRuby must reject the reversed form the same way the browser
    # does instead of letting SSR accept code the client raises on.
    assert_raises(TypeError) { "prefix " + value }
  end

  def test_unknown_style_raises
    klass = Class.new(Funicular::Component) do
      styles do
        shell "app-shell"
      end

      def render
        div { "x" }
      end
    end
    component = klass.new

    assert_raises(NoMethodError) { component.styles.typo_name }
    assert_raises(ArgumentError) { component.styles[:typo] }
  end

  def test_bareword_helper_call_inside_styles_block_raises
    assert_raises(ArgumentError) do
      Class.new(Funicular::Component) do
        styles do
          button base: helper_that_does_not_exist("x")
        end
      end
    end
  end

  def test_duplicate_style_definition_raises
    assert_raises(ArgumentError) do
      Class.new(Funicular::Component) do
        styles do
          shell "a"
          shell "b"
        end
      end
    end
  end

  def test_suspense_fallback_runs_bareword_in_own_component
    klass = Class.new(Funicular::Component) do
      use_suspense :user, ->(resolve, _reject) { resolve.call("u") }

      def render
        div do
          suspense(:user, fallback: -> { span { "loading" } }) do |res|
            span { res[:user] }
          end
        end
      end
    end

    component = klass.new
    vnode = component.build_vdom
    assert_equal "loading", vnode.children.first.children.first

    component.instance_variable_get(:@suspense_data)[:user] = "u"
    component.instance_variable_get(:@suspense_states)[:user] = :resolved
    vnode = component.build_vdom
    assert_equal "u", vnode.children.first.children.first
  end

  def test_error_boundary_fallback_receives_view_context
    fallback = ->(h, error) { h.div(class: "custom-error") { error.message } }
    boundary = Funicular::ErrorBoundary.new(fallback: fallback)
    boundary.catch_error(RuntimeError.new("boom"))
    vnode = boundary.build_vdom

    assert_equal "div", vnode.tag
    assert_equal "custom-error", vnode.props[:class]
    assert_equal ["boom"], vnode.children
  end
end
