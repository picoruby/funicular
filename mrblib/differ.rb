module Funicular
  module VDOM
    class Differ
      def self.diff(old_node, new_node)
        return [Patch.replace(new_node, nil)] if old_node.nil? # old_node is nil for new nodes (insertion)
        return [Patch.remove(old_node)] if new_node.nil? # new_node is nil for removed nodes

        if old_node.is_a?(VNode) && new_node.is_a?(VNode)
          if old_node.type != new_node.type
            return [Patch.replace(new_node, old_node)]
          end

          case old_node.type
          when :text
            # @type var old_node: Funicular::VDOM::Text
            # @type var new_node: Funicular::VDOM::Text
            diff_text(old_node, new_node)
          when :element
            # @type var old_node: Funicular::VDOM::Element
            # @type var new_node: Funicular::VDOM::Element
            diff_element(old_node, new_node)
          when :component
            # @type var old_node: Funicular::VDOM::Component
            # @type var new_node: Funicular::VDOM::Component
            diff_component(old_node, new_node)
          else
            [Patch.replace(new_node, old_node)]
          end
        else
          if old_node == new_node
            []
          elsif old_node.is_a?(String) && new_node.is_a?(String)
            [Patch.text(new_node)]
          else
            [Patch.replace(new_node, old_node)]
          end
        end
      end

      private

      def self.diff_text(old_node, new_node)
        old_node.content == new_node.content ? [] : [Patch.text(new_node.content)]
      end

      def self.diff_element(old_node, new_node)
        patches = [] #: Array[Patch]

        # The same tag name in another namespace is another element
        # (<a> of HTML and <a> of SVG).
        if old_node.tag != new_node.tag || old_node.namespace != new_node.namespace
          return [Patch.replace(new_node, old_node)]
        end

        props_patch = diff_props(old_node.props, new_node.props)
        patches << Patch.props(props_patch) unless props_patch.empty?

        child_patches = diff_children(old_node.children, new_node.children)
        i = 0
        while i < child_patches.length
          patches << child_patches[i]
          i += 1
        end

        patches
      end

      def self.diff_props(old_props, new_props)
        patches = {} #: Hash[Symbol, untyped]
        new_props.each do |key, value|
          # Skip Proc/Lambda values as they are recreated on each render
          # and should be handled by event binding, not props patching
          next if value.is_a?(Proc)
          patches[key] = value if old_props[key] != value
        end
        old_props.keys.each do |key|
          # Skip Proc/Lambda values
          next if old_props[key].is_a?(Proc)
          patches[key] = nil unless new_props.key?(key)
        end
        patches
      end

      def self.diff_children(old_children, new_children)
        # Check if any child has a key
        has_keys = new_children.any? { |child|
          child.is_a?(VNode) && child.respond_to?(:key) && child.key
        }

        if has_keys
          diff_children_with_keys(old_children, new_children)
        else
          diff_children_by_index(old_children, new_children)
        end
      end

      # Produce a single composite patch describing a keyed-children diff.
      #
      # The earlier implementation emitted independent `[index, ...]` patches
      # for inserts, removes and updates. The patcher consumed them as
      # `replaceChild`, which is unsafe whenever insert and remove indices
      # overlap (e.g. switching between two equal-length sets of keyed
      # children with disjoint keys): inserts overwrite old nodes in place,
      # then the descending removes drop the just-inserted new nodes and
      # the DOM ends up empty.
      #
      # The shape is one `Patch.keyed_children(ops, removes)`, applied as
      # three phases by the patcher:
      #   1. removes (descending old_index, against the original DOM snapshot)
      #   2. content updates for kept children (against the snapshot)
      #   3. kept-node moves and inserts in new-index order on the live DOM
      def self.diff_children_with_keys(old_children, new_children)
        # 1. Build key map from old children
        old_key_map = {} #: Hash[untyped, [Integer, child_t]]
        old_children.each_with_index do |child, index|
          if child.is_a?(VNode) && child.respond_to?(:key) && child.key
            old_key_map[child.key] = [index, child]
          end
        end

        matched_old_indices = {} #: Hash[Integer, bool]
        ops = [] #: Array[Patch]
        has_change = false

        # 2. Process new children, recording one op per new position
        new_children.each_with_index do |new_child, new_index|
          if new_child.is_a?(VNode) && new_child.respond_to?(:key) && new_child.key
            key = new_child.key
            if old_key_map[key]
              old_index, old_child = old_key_map[key]
              matched_old_indices[old_index] = true
              child_patches = diff(old_child, new_child)
              ops << Patch.keep(old_index, new_index, child_patches)
              has_change = true if old_index != new_index || !child_patches.empty?
            else
              ops << Patch.insert(new_index, new_child)
              has_change = true
            end
          else
            # Unkeyed new child: positional fallback. Match it with the
            # old child at the same index only when that old child is
            # itself unkeyed (otherwise the keyed old child is matched
            # separately via its key, and the unkeyed new is a fresh insert).
            old_child = old_children[new_index]
            old_is_keyed = old_child.is_a?(VNode) && old_child.respond_to?(:key) && old_child.key
            if old_child.nil? || old_is_keyed
              ops << Patch.insert(new_index, new_child)
              has_change = true
            else
              matched_old_indices[new_index] = true
              child_patches = diff(old_child, new_child)
              ops << Patch.keep(new_index, new_index, child_patches)
              has_change = true unless child_patches.empty?
            end
          end
        end

        # 3. Collect every unmatched old child to remove, keyed or not. An old
        #    child that no new child matched (by key, or positionally for
        #    unkeyed ones) is gone from the new render and must be removed.
        #    Skipping unkeyed olds here left stale nodes in the DOM, e.g. a
        #    "Loading..." placeholder that never disappeared once the keyed
        #    list it was replaced by arrived. Raw String children are text
        #    nodes in the DOM (normalize_children keeps them as Strings), so
        #    they must be collected here as well. normalize_children never
        #    leaves nil in the list, so every entry is a real DOM node.
        removes = [] #: Array[Patch]
        old_children.each_with_index do |old_child, old_index|
          next if matched_old_indices[old_index]
          removes << Patch.remove(old_child, old_index)
          has_change = true
        end

        return [] unless has_change

        [Patch.keyed_children(ops, removes)]
      end

      def self.diff_children_by_index(old_children, new_children)
        patches = [] #: Array[Patch]
        # Collect remove patches separately to apply at the end
        remove_patches = [] #: Array[Patch]
        max_length = [old_children.length, new_children.length].max
        max_length&.times do |i|
          old_child = old_children[i]
          new_child = new_children[i]
          child_patches = diff(old_child, new_child)
          unless child_patches.empty?
            # Check if this is a simple remove patch
            if child_patches.length == 1 && child_patches[0].op == :remove
              remove_patches << Patch.child(i, child_patches)
            else
              patches << Patch.child(i, child_patches)
            end
          end
        end
        # Add remove patches at the end, in descending index order to avoid
        # index shifts. They were collected in ascending order, so walk them
        # backwards (a sort with a block would box the Array for the type
        # inference, and the result with it).
        j = remove_patches.length - 1
        while j >= 0
          patches << remove_patches[j]
          j -= 1
        end
        patches
      end

      def self.diff_component(old_node, new_node)
        if old_node.component_class != new_node.component_class
          return [Patch.replace(new_node, old_node)]
        end
        # Another key is another child, preserve or not. In a list of
        # children the keys are matched before this point; this covers a
        # component that is the root of its parent's render.
        if old_node.key != new_node.key
          return [Patch.replace(new_node, old_node)]
        end

        # The props in two groups. A Proc (a lambda written in render) is
        # a new object in each render, so it tells nothing about the
        # child: only the data props decide if the child is the same.
        data_props_changed = props_changed_excluding_procs?(old_node.props, new_node.props)
        proc_props_changed = proc_props_changed?(old_node.props, new_node.props)
        instance = old_node.instance

        if new_node.props[:preserve]
          # A preserved child keeps its instance whatever changed.
          return [Patch.replace(new_node, old_node)] unless instance # Fallback if instance is missing
        else
          # Without preserve, a change of the data makes a new child.
          if data_props_changed || old_node.children != new_node.children
            return [Patch.replace(new_node, old_node)]
          end
          # No instance to hand the new Procs to: make a new child.
          return [Patch.replace(new_node, old_node)] if proc_props_changed && !instance
        end

        # Copy instance reference so parent's @vdom keeps valid instance refs
        # This is needed for debug.rb's collect_direct_children to work correctly
        new_node.instance = instance
        return [] unless instance

        # Nothing changed (data equal, the same Proc objects, a Method):
        # the child has nothing to render.
        unless data_props_changed || proc_props_changed
          instance.props = new_node.props
          instance.children = new_node.children
          return []
        end

        # The instance stays and renders with the new props. A changed
        # Proc needs that too: the child's elements hold the handlers of
        # its last render, and those call the Procs of the render before.
        old_internal_vdom = instance.vdom
        instance.props = new_node.props
        instance.children = new_node.children
        begin
          new_internal_vdom = instance.build_vdom
        rescue => e
          # As for a new component (VDOM::Renderer#render_component): the
          # console names this component, and the patch of the parent
          # hands the exception to the boundary around this component,
          # not to the one around the parent.
          Funicular.report_component_error(instance.class, "render", e)
          Funicular.note_error_boundary(e, instance.error_boundary) unless Funicular.error_boundary_of(e)
          raise e
        end
        internal_patches = diff(old_internal_vdom, new_internal_vdom)

        # Return a special patch that instructs the patcher to re-bind events
        # Pass new_internal_vdom so patcher can update @vdom after applying patches
        [Patch.update_and_rebind(instance, internal_patches, new_internal_vdom)]
      end

      # True when a Proc prop is not the same object as before, or when a
      # Proc prop came or went.
      def self.proc_props_changed?(old_props, new_props)
        old_props.each do |key, value|
          return true if value.is_a?(Proc) && !value.equal?(new_props[key])
        end
        new_props.each do |key, value|
          return true if value.is_a?(Proc) && !value.equal?(old_props[key])
        end
        false
      end

      # Helper method to check if props changed, excluding Proc/Lambda values
      def self.props_changed_excluding_procs?(old_props, new_props)
        # Get keys excluding Proc/Lambda values
        old_data_keys = old_props.keys.select { |k| !old_props[k].is_a?(Proc) }
        new_data_keys = new_props.keys.select { |k| !new_props[k].is_a?(Proc) }

        # Check if keys changed
        return true if old_data_keys.sort != new_data_keys.sort

        # Check if values changed for data keys
        old_data_keys.any? { |k| old_props[k] != new_props[k] }
      end
    end
  end
end
