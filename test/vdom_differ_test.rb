class VDOMDifferTest < Picotest::Test
  def setup
    @differ = Funicular::VDOM::Differ
  end

  # the Patch class, read when a test runs (the constant is not defined
  # yet when this file loads)
  def patch
    Funicular::VDOM::Patch
  end

  # Basic diff tests
  def test_diff_returns_replace_when_old_is_nil
    new_node = Funicular::VDOM::Element.new('div')
    patches = @differ.diff(nil, new_node)
    assert_equal([patch.replace(new_node, nil)], patches)
  end

  def test_diff_returns_remove_when_new_is_nil
    old_node = Funicular::VDOM::Element.new('div')
    patches = @differ.diff(old_node, nil)
    assert_equal([patch.remove(old_node)], patches)
  end

  def test_diff_text_node_no_change
    old_node = Funicular::VDOM::Text.new('hello')
    new_node = Funicular::VDOM::Text.new('hello')
    patches = @differ.diff(old_node, new_node)
    assert_equal([], patches)
  end

  def test_diff_text_node_changed
    old_node = Funicular::VDOM::Text.new('hello')
    new_node = Funicular::VDOM::Text.new('world')
    patches = @differ.diff(old_node, new_node)
    assert_equal([patch.text('world')], patches)
  end

  def test_diff_string_child_changed
    assert_equal([patch.text('world')], @differ.diff('hello', 'world'))
  end

  def test_nil_child_keeps_sibling_positions
    form = Funicular::VDOM::Element.new('form')
    notice = Funicular::VDOM::Element.new('p')
    old_node = Funicular::VDOM::Element.new('main', {}, [nil, form])
    new_node = Funicular::VDOM::Element.new('main', {}, [notice, form])
    assert_equal([patch.child(0, [patch.replace(notice, '')])], @differ.diff(old_node, new_node))
  end

  def test_diff_element_different_tag
    old_node = Funicular::VDOM::Element.new('div')
    new_node = Funicular::VDOM::Element.new('span')
    patches = @differ.diff(old_node, new_node)
    assert_equal([patch.replace(new_node, old_node)], patches)
  end

  def test_diff_element_same_tag_no_props_change
    old_node = Funicular::VDOM::Element.new('div', {class: 'foo'})
    new_node = Funicular::VDOM::Element.new('div', {class: 'foo'})
    patches = @differ.diff(old_node, new_node)
    assert_equal([], patches)
  end

  def test_diff_element_props_changed
    old_node = Funicular::VDOM::Element.new('div', {class: 'foo'})
    new_node = Funicular::VDOM::Element.new('div', {class: 'bar'})
    patches = @differ.diff(old_node, new_node)
    assert_equal([patch.props({class: 'bar'})], patches)
  end

  def test_diff_element_props_added
    old_node = Funicular::VDOM::Element.new('div')
    new_node = Funicular::VDOM::Element.new('div', {class: 'foo'})
    patches = @differ.diff(old_node, new_node)
    assert_equal([patch.props({class: 'foo'})], patches)
  end

  def test_diff_element_props_removed
    old_node = Funicular::VDOM::Element.new('div', {class: 'foo'})
    new_node = Funicular::VDOM::Element.new('div')
    patches = @differ.diff(old_node, new_node)
    assert_equal([patch.props({class: nil})], patches)
  end

  # Children diff tests - index-based (no keys)
  # Test via Element diff since diff_children is private
  def test_diff_children_by_index_no_change
    old_element = Funicular::VDOM::Element.new('ul', {}, [
      Funicular::VDOM::Element.new('li'),
      Funicular::VDOM::Element.new('li')
    ])
    new_element = Funicular::VDOM::Element.new('ul', {}, [
      Funicular::VDOM::Element.new('li'),
      Funicular::VDOM::Element.new('li')
    ])
    patches = @differ.diff(old_element, new_element)
    assert_equal([], patches)
  end

  def test_diff_children_by_index_child_changed
    old_element = Funicular::VDOM::Element.new('ul', {}, [
      Funicular::VDOM::Element.new('li', {class: 'foo'}),
      Funicular::VDOM::Element.new('li')
    ])
    new_element = Funicular::VDOM::Element.new('ul', {}, [
      Funicular::VDOM::Element.new('li', {class: 'bar'}),
      Funicular::VDOM::Element.new('li')
    ])
    patches = @differ.diff(old_element, new_element)
    assert_equal(1, patches.length)
    assert_equal(:child, patches[0].op)
    assert_equal(0, patches[0].index) # Child index 0
    assert_equal([patch.props({class: 'bar'})], patches[0].patches)
  end

  def test_diff_children_by_index_child_added
    old_element = Funicular::VDOM::Element.new('ul', {}, [
      Funicular::VDOM::Element.new('li')
    ])
    new_element = Funicular::VDOM::Element.new('ul', {}, [
      Funicular::VDOM::Element.new('li'),
      Funicular::VDOM::Element.new('li')
    ])
    patches = @differ.diff(old_element, new_element)
    assert_equal(1, patches.length)
    assert_equal(1, patches[0].index) # Child index 1
    new_li = new_element.children[1]
    assert_equal([patch.replace(new_li, nil)], patches[0].patches)
  end

  def test_diff_children_by_index_child_removed
    old_element = Funicular::VDOM::Element.new('ul', {}, [
      Funicular::VDOM::Element.new('li'),
      Funicular::VDOM::Element.new('li')
    ])
    new_element = Funicular::VDOM::Element.new('ul', {}, [
      Funicular::VDOM::Element.new('li')
    ])
    patches = @differ.diff(old_element, new_element)
    assert_equal(1, patches.length)
    assert_equal(1, patches[0].index) # Child index 1
    old_li = old_element.children[1]
    assert_equal([patch.remove(old_li)], patches[0].patches)
  end

  # Children diff tests - key-based
  def test_diff_children_with_keys_no_change
    old_element = Funicular::VDOM::Element.new('ul', {}, [
      Funicular::VDOM::Element.new('li', {key: 'a'}),
      Funicular::VDOM::Element.new('li', {key: 'b'})
    ])
    new_element = Funicular::VDOM::Element.new('ul', {}, [
      Funicular::VDOM::Element.new('li', {key: 'a'}),
      Funicular::VDOM::Element.new('li', {key: 'b'})
    ])
    patches = @differ.diff(old_element, new_element)
    assert_equal([], patches)
  end

  def test_diff_children_with_keys_reordered
    old_element = Funicular::VDOM::Element.new('ul', {}, [
      Funicular::VDOM::Element.new('li', {key: 'a', class: 'first'}),
      Funicular::VDOM::Element.new('li', {key: 'b', class: 'second'})
    ])
    new_element = Funicular::VDOM::Element.new('ul', {}, [
      Funicular::VDOM::Element.new('li', {key: 'b', class: 'second'}),
      Funicular::VDOM::Element.new('li', {key: 'a', class: 'first'})
    ])
    patches = @differ.diff(old_element, new_element)
    assert_equal(1, patches.length)
    assert_equal(:keyed_children, patches[0].op)
    ops = patches[0].ops
    assert_equal(patch.keep(1, 0, []), ops[0])
    assert_equal(patch.keep(0, 1, []), ops[1])
    assert_equal([], patches[0].removes)
  end

  def test_diff_children_with_keys_element_added
    old_element = Funicular::VDOM::Element.new('ul', {}, [
      Funicular::VDOM::Element.new('li', {key: 'a'}),
      Funicular::VDOM::Element.new('li', {key: 'b'})
    ])
    new_element = Funicular::VDOM::Element.new('ul', {}, [
      Funicular::VDOM::Element.new('li', {key: 'a'}),
      Funicular::VDOM::Element.new('li', {key: 'c'}),
      Funicular::VDOM::Element.new('li', {key: 'b'})
    ])
    patches = @differ.diff(old_element, new_element)
    assert_equal(1, patches.length)
    assert_equal(:keyed_children, patches[0].op)
    ops = patches[0].ops
    removes = patches[0].removes
    # 'a' kept at index 0
    assert_equal(:keep, ops[0].op)
    assert_equal(0, ops[0].index) # old_index
    assert_equal(0, ops[0].new_index)
    # 'c' inserted at new_index 1
    assert_equal(:insert, ops[1].op)
    assert_equal(1, ops[1].new_index)
    assert_equal('c', ops[1].node.key)
    # 'b' kept (old_index=1 -> new_index=2)
    assert_equal(:keep, ops[2].op)
    assert_equal(1, ops[2].index) # old_index
    assert_equal(2, ops[2].new_index)
    # No removes
    assert_equal([], removes)
  end

  def test_diff_children_with_keys_element_removed
    old_element = Funicular::VDOM::Element.new('ul', {}, [
      Funicular::VDOM::Element.new('li', {key: 'a'}),
      Funicular::VDOM::Element.new('li', {key: 'b'}),
      Funicular::VDOM::Element.new('li', {key: 'c'})
    ])
    new_element = Funicular::VDOM::Element.new('ul', {}, [
      Funicular::VDOM::Element.new('li', {key: 'a'}),
      Funicular::VDOM::Element.new('li', {key: 'c'})
    ])
    patches = @differ.diff(old_element, new_element)
    assert_equal(1, patches.length)
    assert_equal(:keyed_children, patches[0].op)
    ops = patches[0].ops
    removes = patches[0].removes
    # 'a' kept at old_index=0 -> new_index=0
    assert_equal(:keep, ops[0].op)
    assert_equal(0, ops[0].index)
    assert_equal(0, ops[0].new_index)
    # 'c' kept at old_index=2 -> new_index=1
    assert_equal(:keep, ops[1].op)
    assert_equal(2, ops[1].index)
    assert_equal(1, ops[1].new_index)
    # 'b' (old_index=1) removed
    assert_equal(1, removes.length)
    assert_equal(:remove, removes[0].op)
    assert_equal(1, removes[0].index) # old_index
    assert_equal('b', removes[0].node.key)
  end

  def test_diff_children_with_keys_removes_unmatched_unkeyed_old
    # Regression: switching from an unkeyed placeholder to a keyed list must
    # remove the placeholder. Previously unkeyed unmatched old children were
    # left in place, so e.g. a "Loading..." node never disappeared once the
    # keyed message list replaced it.
    old_element = Funicular::VDOM::Element.new('div', {}, [
      Funicular::VDOM::Element.new('div', {}) # unkeyed placeholder
    ])
    new_element = Funicular::VDOM::Element.new('div', {}, [
      Funicular::VDOM::Element.new('li', {key: 'a'}),
      Funicular::VDOM::Element.new('li', {key: 'b'})
    ])
    patches = @differ.diff(old_element, new_element)
    assert_equal(1, patches.length)
    assert_equal(:keyed_children, patches[0].op)
    ops = patches[0].ops
    removes = patches[0].removes
    # both keyed children inserted
    assert_equal(:insert, ops[0].op)
    assert_equal('a', ops[0].node.key)
    assert_equal(:insert, ops[1].op)
    assert_equal('b', ops[1].node.key)
    # the unkeyed placeholder at old_index 0 is removed
    assert_equal(1, removes.length)
    assert_equal(0, removes[0].index) # old_index
    assert_nil(removes[0].node.key)
  end

  def test_diff_children_with_keys_removes_unmatched_string_old
    # A raw String child is a text node in the DOM. When the keyed list
    # replaces it, it must be collected in removes like any other child;
    # otherwise the text stays visible after the keyed children arrive.
    old_element = Funicular::VDOM::Element.new('div', {}, ['Loading...'])
    new_element = Funicular::VDOM::Element.new('div', {}, [
      Funicular::VDOM::Element.new('li', {key: 'a'}),
      Funicular::VDOM::Element.new('li', {key: 'b'})
    ])
    patches = @differ.diff(old_element, new_element)
    assert_equal(1, patches.length)
    assert_equal(:keyed_children, patches[0].op)
    ops = patches[0].ops
    removes = patches[0].removes
    assert_equal(:insert, ops[0].op)
    assert_equal(:insert, ops[1].op)
    assert_equal([patch.remove('Loading...', 0)], removes)
  end

  def test_diff_children_with_keys_removes_trailing_string_old
    # ['x', li a] -> [li a]: the keyed li is matched by key, the String at
    # old_index 0 is unmatched and must be removed.
    old_element = Funicular::VDOM::Element.new('div', {}, [
      'x',
      Funicular::VDOM::Element.new('li', {key: 'a'})
    ])
    new_element = Funicular::VDOM::Element.new('div', {}, [
      Funicular::VDOM::Element.new('li', {key: 'a'})
    ])
    patches = @differ.diff(old_element, new_element)
    assert_equal(1, patches.length)
    ops = patches[0].ops
    removes = patches[0].removes
    assert_equal([patch.keep(1, 0, [])], ops)
    assert_equal([patch.remove('x', 0)], removes)
  end

  def test_diff_children_with_keys_element_props_changed
    old_element = Funicular::VDOM::Element.new('ul', {}, [
      Funicular::VDOM::Element.new('li', {key: 'a', class: 'foo'}),
      Funicular::VDOM::Element.new('li', {key: 'b', class: 'bar'})
    ])
    new_element = Funicular::VDOM::Element.new('ul', {}, [
      Funicular::VDOM::Element.new('li', {key: 'a', class: 'baz'}),
      Funicular::VDOM::Element.new('li', {key: 'b', class: 'bar'})
    ])
    patches = @differ.diff(old_element, new_element)
    assert_equal(1, patches.length)
    assert_equal(:keyed_children, patches[0].op)
    ops = patches[0].ops
    # 'a' kept with props change
    assert_equal(:keep, ops[0].op)
    assert_equal(0, ops[0].index) # old_index
    assert_equal(0, ops[0].new_index)
    assert_equal([patch.props({class: 'baz'})], ops[0].patches) # child_patches
    # 'b' kept with no change
    assert_equal(:keep, ops[1].op)
    assert_equal([], ops[1].patches)
  end

  def test_diff_children_with_keys_mixed_with_without_keys
    old_element = Funicular::VDOM::Element.new('ul', {}, [
      Funicular::VDOM::Element.new('li', {key: 'a'}),
      Funicular::VDOM::Element.new('span') # No key
    ])
    new_element = Funicular::VDOM::Element.new('ul', {}, [
      Funicular::VDOM::Element.new('li', {key: 'a'}),
      Funicular::VDOM::Element.new('p') # No key, different tag
    ])
    patches = @differ.diff(old_element, new_element)
    # Should detect change in unkeyed child at index 1
    assert_equal(1, patches.length)
    assert_equal(:keyed_children, patches[0].op)
    ops = patches[0].ops
    # 'a' kept
    assert_equal(:keep, ops[0].op)
    # unkeyed span->p triggers replace inside keep
    assert_equal(:keep, ops[1].op)
    assert_equal(1, ops[1].index) # old_index
    assert_equal(1, ops[1].new_index)
    assert_equal([patch.replace(new_element.children[1], old_element.children[1])], ops[1].patches)
  end

  # Component diff tests
  def test_diff_component_different_class
    old_node = Funicular::VDOM::Component.new(String, {foo: 'bar'})
    new_node = Funicular::VDOM::Component.new(Array, {foo: 'bar'})
    patches = @differ.diff(old_node, new_node)
    assert_equal([patch.replace(new_node, old_node)], patches)
  end

  def test_diff_component_same_class_same_props
    old_node = Funicular::VDOM::Component.new(String, {foo: 'bar'})
    new_node = Funicular::VDOM::Component.new(String, {foo: 'bar'})
    patches = @differ.diff(old_node, new_node)
    assert_equal([], patches)
  end

  def test_diff_component_same_class_different_props_without_preserve
    old_node = Funicular::VDOM::Component.new(String, {foo: 'bar'})
    new_node = Funicular::VDOM::Component.new(String, {foo: 'baz'})
    patches = @differ.diff(old_node, new_node)
    assert_equal([patch.replace(new_node, old_node)], patches)
  end

  # A component that is the root of its parent's render is not in a list
  # of children, where the keys are matched. Another key is another child
  # there too, even with preserve (outlet makes a page this way).
  def test_diff_component_with_another_key_is_replaced_even_with_preserve
    old_node = Funicular::VDOM::Component.new(String, {preserve: true, key: 'page:/a'})
    old_node.instance = Object.new
    new_node = Funicular::VDOM::Component.new(String, {preserve: true, key: 'page:/b'})
    patches = @differ.diff(old_node, new_node)
    assert_equal([patch.replace(new_node, old_node)], patches)
  end
end
