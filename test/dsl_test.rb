# Bareword component DSL (0.4.0): collision detection, render context
# guard, the p-tag guard, and the styles cleanroom. The CRuby twin is
# minitest/dsl_test.rb; behaviors that differ between the VMs (attr_*
# firing method_added on CRuby but not on mruby) are asserted in the
# suite that observes them.
class DSLTest < Picotest::Test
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

    assert_equal("div", vnode.tag)
    assert_equal(["h1", "ul"], vnode.children.map { |c| c.tag })
    assert_equal(2, vnode.children[1].children.size)
  end

  def test_text_and_structure_tags_build_elements
    klass = Class.new(Funicular::Component) do
      def render
        div do
          strong { "s" }
          # A local variable named i: with a block, i is still the tag.
          ["x"].each_with_index do |item, i|
            i(class: "n#{i}") { item }
            i { item }
          end
          dl do
            dt { "term" }
            dd { "definition" }
          end
          figure do
            figcaption { "caption" }
          end
        end
      end
    end

    vnode = klass.new.build_vdom

    assert_equal(["strong", "i", "i", "dl", "figure"], vnode.children.map { |c| c.tag })
    assert_equal("n0", vnode.children[1].props[:class])
    assert_equal(["dt", "dd"], vnode.children[3].children.map { |c| c.tag })
  end

  # ---- SVG ----

  def test_svg_builder_makes_elements_of_the_svg_namespace
    klass = Class.new(Funicular::Component) do
      def render
        div do
          svg(viewBox: "0 0 10 10") do |s|
            s.rect(x: 1, y: 2)
            s.g(class: "bars") do
              s.text(x: 0) { "label" }
              s.a(href: "/x") { s.circle(r: 3) }
            end
            s.tag(:linearGradient, id: "grad")
          end
          a(href: "/y") { "html link" }
        end
      end
    end

    root = klass.new.build_vdom
    svg = root.children[0]
    assert_equal(nil, root.namespace)
    assert_equal("svg", svg.tag)
    assert_equal(:svg, svg.namespace)
    assert_equal("0 0 10 10", svg.props[:viewBox])
    assert_equal(["rect", "g", "linearGradient"], svg.children.map { |c| c.tag })
    assert_equal([:svg, :svg, :svg], svg.children.map { |c| c.namespace })
    group = svg.children[1]
    assert_equal(["text", "a"], group.children.map { |c| c.tag })
    assert_equal([:svg, :svg], group.children.map { |c| c.namespace })
    assert_equal(:svg, group.children[1].children[0].namespace)
    # The same tag name outside the svg block is an HTML element.
    assert_equal("a", root.children[1].tag)
    assert_equal(nil, root.children[1].namespace)
  end

  def test_block_of_an_svg_element_takes_the_builder
    klass = Class.new(Funicular::Component) do
      def render
        svg do |s|
          s.g { |g| g.rect(x: 1) }
        end
      end
    end

    rect = klass.new.build_vdom.children[0].children[0]
    assert_equal("rect", rect.tag)
    assert_equal(:svg, rect.namespace)
  end

  def test_html_in_foreign_object_uses_the_html_tags
    klass = Class.new(Funicular::Component) do
      def render
        svg do |s|
          s.foreignObject(width: 50) do
            div { span { "html" } }
          end
        end
      end
    end

    foreign = klass.new.build_vdom.children[0]
    assert_equal(:svg, foreign.namespace)
    assert_equal("div", foreign.children[0].tag)
    assert_equal(nil, foreign.children[0].namespace)
  end

  def test_svg_tag_makes_the_root_of_a_component
    klass = Class.new(Funicular::Component) do
      def render
        svg_tag(:g, class: "bar") do |s|
          s.rect(width: props[:width])
        end
      end
    end

    root = klass.new(width: 7).build_vdom
    assert_equal("g", root.tag)
    assert_equal(:svg, root.namespace)
    assert_equal(:svg, root.children[0].namespace)
    assert_equal(7, root.children[0].props[:width])
  end

  def test_tag_svg_raises_and_names_the_svg_helper
    klass = Class.new(Funicular::Component) do
      def render
        tag(:svg) { "x" }
      end
    end

    error = nil
    begin
      klass.new.build_vdom
    rescue ArgumentError => e
      error = e
    end
    assert_equal(ArgumentError, error.class)
    assert_equal(true, error.message.include?("svg(props) { |s| ... }"))
  end

  def test_html_tag_directly_in_an_svg_element_raises
    klass = Class.new(Funicular::Component) do
      def render
        svg do |s|
          tag(:rect, x: 1)
        end
      end
    end

    error = nil
    begin
      klass.new.build_vdom
    rescue ArgumentError => e
      error = e
    end
    assert_equal(ArgumentError, error.class)
    assert_equal(true, error.message.include?("s.rect"))
  end

  def test_svg_builder_takes_a_hash_only
    klass = Class.new(Funicular::Component) do
      def render
        svg do |s|
          s.text("label")
        end
      end
    end

    error = nil
    begin
      klass.new.build_vdom
    rescue ArgumentError => e
      error = e
    end
    assert_equal(ArgumentError, error.class)
    assert_equal(true, error.message.include?("s.text"))
  end

  def test_svg_namespace_is_part_of_element_equality
    html = Funicular::VDOM::Element.new("a", {}, [])
    svg = Funicular::VDOM::Element.new("a", {}, [], :svg)
    assert_equal(false, html == svg)
    patches = Funicular::VDOM::Differ.diff(html, svg)
    assert_equal(:replace, patches[0].op)
  end

  def test_defining_reserved_tag_name_raises_at_class_definition
    assert_raise(Funicular::DSLCollisionError) do
      Class.new(Funicular::Component) do
        def label
        end
      end
    end
  end

  def test_attr_accessor_collision_is_caught_at_first_build
    # attr_accessor does not fire method_added on mruby; the mount-time
    # sweep catches it instead.
    klass = Class.new(Funicular::Component) do
      attr_accessor :label

      def render
        div { "x" }
      end
    end

    assert_raise(Funicular::DSLCollisionError) { klass.new.build_vdom }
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

    assert_raise(Funicular::DSLCollisionError) { klass.new.build_vdom }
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

    assert_equal("label", vnode.children.first.tag)
    assert_equal(["custom"], vnode.children.first.children)
  end

  def test_render_with_parameter_raises_migration_error
    klass = Class.new(Funicular::Component) do
      def render(h)
        h
      end
    end

    assert_raise(Funicular::DSLCollisionError) { klass.new.build_vdom }
  end

  def test_p_with_non_hash_raises_with_hint
    klass = Class.new(Funicular::Component) do
      def render
        div { p "debug me" }
      end
    end

    assert_raise(ArgumentError) { klass.new.build_vdom }
  end

  def test_p_with_hash_builds_paragraph
    klass = Class.new(Funicular::Component) do
      def render
        p(class: "para") { "text" }
      end
    end

    vnode = klass.new.build_vdom

    assert_equal("p", vnode.tag)
    assert_equal(["text"], vnode.children)
  end

  def test_tag_outside_render_raises
    klass = Class.new(Funicular::Component) do
      def render
        div { "x" }
      end
    end
    component = klass.new
    component.build_vdom

    assert_raise(Funicular::RenderContextError) { component.div { "outside" } }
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

    assert_equal("app-shell", vnode.props[:class])
    assert_equal("display-class", vnode.children[0].props[:class])
    assert_equal("btn btn--primary", vnode.children[1].props[:class])
    assert_equal("btn btn--on extra", vnode.children[2].props[:class])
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
    assert_equal("field-base col-span-2", vnode.props[:class])

    value = klass.new.styles.field
    combined = value + "!"
    assert_equal(Funicular::StyleValue, combined.class)
    assert_equal("field-base!", combined.to_s)
    assert_equal("field-basefield-base", (value + value).to_s)
    # Like String#+: non-String operands raise instead of being to_s-ed.
    assert_raise(TypeError) { value + 123 }
    # String#+ on this VM never coerces via to_str; the reversed form
    # raises here exactly like it does on the CRuby SSR side.
    assert_raise(TypeError) { "prefix " + value }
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

    assert_raise(NoMethodError) { component.styles.typo_name }
    assert_raise(ArgumentError) { component.styles[:typo] }
  end

  def test_bareword_helper_call_inside_styles_block_raises
    assert_raise(ArgumentError) do
      Class.new(Funicular::Component) do
        styles do
          button base: helper_that_does_not_exist("x")
        end
      end
    end
  end

  def test_duplicate_style_definition_raises
    assert_raise(ArgumentError) do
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
    assert_equal("loading", vnode.children.first.children.first)

    component.instance_variable_get(:@suspense_data)[:user] = "u"
    component.instance_variable_get(:@suspense_states)[:user] = :resolved
    vnode = component.build_vdom
    assert_equal("u", vnode.children.first.children.first)
  end

  def test_link_to_forwards_method_kwarg
    klass = Class.new(Funicular::Component) do
      attr_reader :action

      def render
        link_to("/x", method: :delete, class: "danger") { "Del" }
      end

      def handle_link_with_method(path, method)
        @action = [path, method]
      end
    end

    component = klass.new
    vnode = component.build_vdom

    assert_equal("danger", vnode.props[:class])
    vnode.props[:onclick].call(FakeEvent.new)
    assert_equal(["/x", :delete], component.action)
  end

  class FakeEvent
    def preventDefault; end
  end
end
