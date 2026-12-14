module Funicular
  module VDOM
    class Patcher
      # boundary: the ErrorBoundary around the component that patches. The
      # components this patcher makes get it (see Renderer#initialize).
      def initialize(doc = nil, runtime = nil, boundary = nil)
        @doc = doc || JS.document
        @runtime = runtime
        @boundary = boundary
      end

      def apply(element, patches)
        return element if patches.empty?
        result = element
        # while loops, not each: a block inside a block keeps the method
        # off the AOT compiler, and the loops here nest
        pi = 0
        while pi < patches.length
          patch = patches[pi]
          pi += 1
          case patch.op
          when :replace
            new_vnode = patch.node
            old_vnode = patch.old
            unmount_component(old_vnode)
            new_element = create_element(new_vnode)
            if parent = element.parentElement
              parent.replaceChild(new_element, element)
              result = new_element
            end
          when :props
            # Props patches only make sense for Element nodes (text nodes have
            # no attributes); narrow before delegating.
            props_patch = patch.props
            update_props(element, props_patch) if props_patch && element.is_a?(JS::Element)
          when :text
            # a fresh String: the content is shared with the VNode, and the
            # JS boundary takes a copy of its own
            element[:nodeValue] = patch.content.to_s.dup
          when :update_and_rebind
            instance = patch.instance
            next unless instance
            internal_patches = patch.patches
            new_vdom = patch.vdom
            old_dom_element = instance.dom_element

            # Apply internal patches and get the potentially new root element
            new_dom_element = Patcher.new(@doc, instance.runtime, instance.error_boundary_for_children).apply(old_dom_element, internal_patches)

            # Update the instance's reference to its root DOM element if it
            # changed. The new root must also become this apply's return
            # value; otherwise a caller that stores the result (for example
            # the keyed_children snapshot) keeps pointing at a detached node.
            if new_dom_element != old_dom_element && new_dom_element.is_a?(JS::Element)
              instance.dom_element = new_dom_element
              result = new_dom_element
            end

            # Update the instance's VDOM to the new one AFTER applying patches
            instance.vdom = new_vdom

            # Re-collect refs using the new DOM element
            if new_dom_element.is_a?(JS::Element)
              instance.collect_refs(new_dom_element, new_vdom)

              # Re-bind events using the new DOM element
              instance.cleanup_events
              instance.bind_events(new_dom_element, new_vdom)
            end

            # Call component_updated on the child instance
            instance.run_component_updated
          when :update_props
            # Update component props - element is the component's DOM element
            # The component instance needs to be retrieved and updated
            # This is handled at a higher level (in Component#re_render)
            # For now, we just return the element as-is
          when :remove
            old_vnode = patch.node
            unmount_component(old_vnode)
            element.parentElement&.removeChild(element)
          when :keyed_children
            # Composite patch produced by Differ.diff_children_with_keys.
            # Applied in three phases against `element`:
            #   1. snapshot DOM children, then remove unmatched keyed old
            #      children (descending old_index so the snapshot indices
            #      remain valid as removes happen).
            #   2. apply content updates to kept children. The
            #      lookup is by snapshot[old_index], so updates are stable
            #      regardless of removals.
            #   3. place kept and new children at their new_index using
            #      insertBefore on the live DOM. Ops are already in ascending
            #      new_index order, so each placement fixes the next position.
            #
            # Phase 3 tracks the live child order in a Ruby array instead of
            # re-reading childNodes per op. Every childNodes.to_a allocates a
            # fresh JS::Object wrapper per node, so wrappers of the same DOM
            # node never compare equal and the read itself is O(n) across the
            # wasm boundary. Identity is therefore decided with equal? on the
            # snapshot objects, which is both exact and free.
            ops = patch.ops
            removes = patch.removes

            snapshot = VDOM.child_nodes(element)

            # Phase 1: removes (descending old_index). The differ collected
            # them in ascending old_index order, so walk them backwards.
            r = removes.length - 1
            while r >= 0
              entry = removes[r]
              r -= 1
              old_index = entry.index
              next if old_index.nil?
              old_vnode = entry.node
              target = snapshot[old_index]
              next if target.nil?
              unmount_component(old_vnode)
              parent_el = target.parentElement
              parent_el.removeChild(target) if parent_el
              snapshot[old_index] = nil
            end

            # Phase 2: updates against the snapshot
            oi = 0
            while oi < ops.length
              op = ops[oi]
              oi += 1
              next unless op.op == :keep
              old_index = op.index
              next if old_index.nil?
              child_patches = op.patches
              next if child_patches.empty?
              target = snapshot[old_index]
              next if target.nil?
              snapshot[old_index] = apply(target, child_patches)
            end

            # Phase 3: moves and inserts in ascending new_index order.
            # `live` mirrors the DOM child order after phases 1 and 2 and is
            # updated alongside every DOM mutation, so a node already sitting
            # at new_index is left untouched (no detach/re-attach).
            live = snapshot.compact #: Array[untyped]
            oj = 0
            while oj < ops.length
              op = ops[oj]
              oj += 1
              next if op.nil?
              new_index = op.new_index
              next if new_index.nil?
              case op.op
              when :keep
                old_index = op.index
                next if old_index.nil?
                new_node = snapshot[old_index]
              when :insert
                new_node = create_element(op.node)
              else
                next
              end
              next if new_node.nil?
              current = live[new_index]
              next if current.equal?(new_node)
              li = 0
              while li < live.length
                if live[li].equal?(new_node)
                  live.delete_at(li)
                else
                  li += 1
                end
              end
              if new_index < live.length
                live.insert(new_index, new_node)
              else
                live << new_node
              end
              next unless element.is_a?(JS::Element)
              if current.nil?
                element.appendChild(new_node)
              else
                element.insertBefore(new_node, current)
              end
            end
          when :child
            child_index = patch.index
            next if child_index.nil?
            child_patches = patch.patches
            children = VDOM.child_nodes(element)
            child_element = children[child_index]
            if child_element.nil?
              # No existing child at this index - we need to create new elements
              ci = 0
              while ci < child_patches.length
                child_patch = child_patches[ci]
                ci += 1
                case child_patch.op
                when :replace
                  new_child_element = create_element(child_patch.node)
                  element.appendChild(new_child_element) if element.is_a?(JS::Element)
                when :remove
                  # Nothing to remove if child doesn't exist
                when :child
                  # This shouldn't happen at the top level of child_patches
                  # But if it does, recursively process it
                end
              end
            elsif child_element.is_a?(JS::Object)
              # Recurse into the child node. apply handles both Element and
              # text Node cases (the latter via :text or :replace).
              apply(child_element, child_patches)
            end
          end
        end
        result
      end

      private

      # The components of a node that leaves the tree: the node itself, or
      # the ones in an element (at any depth). A component takes its own
      # subtree with it (Component#leave_tree).
      def unmount_component(vnode)
        if vnode.is_a?(VDOM::Component)
          instance = vnode.instance
          instance.leave_tree if instance
        elsif vnode.is_a?(VDOM::Element)
          children = vnode.children
          i = 0
          while i < children.length
            unmount_component(children[i])
            i += 1
          end
        end
      end

      def update_props(element, props_patch)
        return unless element.is_a?(JS::Element)

        props_patch.each do |key, value|
          key_str = key.to_s
          normalized_key = key_str.downcase

          # Skip event handlers (handled by bind_events)
          next if VDOM.event_attribute?(normalized_key)
          next if VDOM.behavior_prop?(key_str)

          # Skip updating value for focused input/textarea elements
          if key_str == "value"
            tag_name = element[:tagName].to_s.downcase
            if (tag_name == "input" || tag_name == "textarea")
              active_element = @doc[:activeElement]
              if active_element && element == active_element
                next
              end
              # Use property instead of attribute for value
              element[:value] = value.to_s
              next
            end
          end

          # Block javascript: URIs in URL attributes
          if VDOM.blocked_attribute?(normalized_key, value)
            puts "[WARN] Funicular: Blocked potentially malicious value for attribute '#{key_str}'."
            next
          end

          # Handle boolean attributes
          if BOOLEAN_ATTRIBUTES.include?(normalized_key)
            if value.nil? || value.to_s == "false"
              element.removeAttribute(key_str)
              element[key_str] = false
            else
              element.setAttribute(key_str, key_str)
              element[key_str] = true
            end
          elsif value.nil?
            element.removeAttribute(key_str)
          else
            element.setAttribute(key_str, value.to_s)
          end
        end
      end

      def create_element(vnode)
        return @doc.createTextNode(vnode) if vnode.is_a?(String)
        if vnode.is_a?(Array)
          # Arrays should have been flattened in VDOM::Element.normalize_children
          # Create a wrapper div as fallback
          wrapper = @doc.createElement("div")
          wi = 0
          while wi < vnode.length
            child = vnode[wi]
            wi += 1
            if child.is_a?(VNode)
              wrapper.appendChild(create_element(child))
            elsif child.is_a?(String)
              wrapper.appendChild(@doc.createTextNode(child))
            end
          end
          return wrapper
        end
        raise "Invalid vnode: #{vnode.class}" unless vnode.is_a?(VNode)
        case vnode.type
        when :text
          raise "Expected Text vnode" unless vnode.is_a?(Text)
          @doc.createTextNode(vnode.content.dup)
        when :element
          raise "Expected Element vnode" unless vnode.is_a?(Element)
          element = if vnode.namespace == :svg
            # No signature in picoruby-wasm: JS::Object#method_missing calls it.
            @doc.createElementNS(SVG_NAMESPACE, vnode.tag) # steep:ignore NoMethod
          else
            @doc.createElement(vnode.tag)
          end
          props = vnode.props
          keys = props.keys
          ki = 0
          while ki < keys.length
            key = keys[ki]
            value = props[key]
            ki += 1
            key_str = key.to_s
            normalized_key = key_str.downcase
            next if VDOM.event_attribute?(normalized_key)
            next if VDOM.behavior_prop?(key_str)
            if VDOM.blocked_attribute?(normalized_key, value)
              puts "[WARN] Funicular: Blocked potentially malicious value for attribute '#{key_str}'."
              next
            end
            if key_str == "value" && (vnode.tag == "input" || vnode.tag == "textarea")
              element[:value] = value.to_s
            elsif BOOLEAN_ATTRIBUTES.include?(normalized_key)
              if value.nil? || value.to_s == "false"
                element[key_str] = false
              else
                element.setAttribute(key_str, key_str)
                element[key_str] = true
              end
            else
              element.setAttribute(key_str, value.to_s)
            end
          end
          children = vnode.children
          chi = 0
          while chi < children.length
            child = children[chi]
            chi += 1
            if child.is_a?(VNode)
              element.appendChild(create_element(child))
            elsif child.is_a?(String)
              text_node = @doc.createTextNode(child)
              element.appendChild(text_node)
            elsif child.is_a?(Array)
              cj = 0
              while cj < child.length
                c = child[cj]
                cj += 1
                if c.is_a?(VNode)
                  element.appendChild(create_element(c))
                elsif c.is_a?(String)
                  text_node = @doc.createTextNode(c)
                  element.appendChild(text_node)
                end
              end
            end
          end
          element
        when :component
          raise "Expected Component vnode" unless vnode.is_a?(Component)
          Renderer.new(@doc, vnode.runtime || @runtime, @boundary).render(vnode, nil)
        else
          raise "Unknown vnode type: #{vnode.type}"
        end
      end
    end
  end
end
