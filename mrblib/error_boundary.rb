module Funicular
  # ErrorBoundary component catches errors from child components and displays
  # a fallback UI instead of crashing the entire application.
  #
  # Usage:
  #   component(ErrorBoundary) do
  #     component(RiskyComponent)
  #   end
  #
  # With custom fallback:
  #   component(ErrorBoundary, fallback: ->(h, error) { h.div { "Error: #{error.message}" } }) do
  #     component(RiskyComponent)
  #   end
  #
  # Props:
  #   - fallback: Proc or Method that receives (view_context, error) and
  #     returns VDOM. NOTE: unlike everywhere else, the fallback cannot use
  #     bareword tags. The proc is created in the parent component's scope
  #     but runs during the boundary's render, where only the boundary's
  #     cursor is active; a bareword tag would dispatch against the parent
  #     and raise RenderContextError. Build elements through the view
  #     context argument (`h.div { ... }`) instead.
  #   - on_error: Optional callback when error is caught (for logging, reporting)
  #
  class ErrorBoundary < Component
    attr_accessor :error_caught_during_render

    def initialize_state
      { has_error: false, error: nil, error_info: nil }
    end

    # Called when a child component raises an error during rendering
    # Returns true to indicate the error was handled and should not propagate
    def catch_error(error, error_info = nil)
      # Update state to show fallback UI
      @state[:has_error] = true
      @state[:error] = error
      @state[:error_info] = error_info
      @state_accessor = nil

      # Mark that we caught an error (used to prevent @vdom overwrite)
      @error_caught_during_render = true

      # Call on_error callback if provided
      if props[:on_error]
        begin
          props[:on_error].call(error, error_info)
        rescue => callback_error
          Funicular.report_error("the on_error callback of #{self.class}", callback_error)
        end
      end

      # Report to debug module
      Funicular::Debug.report_error(self, error, error_info) if Funicular::Debug.enabled?

      true # Indicate error was handled
    end

    # The components in the block of this boundary get this boundary.
    def error_boundary_for_children
      self
    end

    # Show the fallback for an exception that came up after the first
    # render of this boundary: a component below it rendered in a patch
    # of its own, or one of its hooks (component_mounted,
    # component_updated) raised. The boundary is in the document, so it
    # renders in place: its subtree leaves, the fallback comes.
    #
    # True when the fallback is there. The component that raised does not
    # raise to its caller then (Component#hand_to_error_boundary).
    def show_error(error, error_info = nil)
      return false unless @dom_element && @vdom
      catch_error(error, error_info)
      was_updating = @updating
      @updating = true
      begin
        render_update
      ensure
        @updating = was_updating
      end
      notify_mounted_children
      true
    end

    # Reset the error boundary to try rendering children again
    def reset
      begin
        patch(has_error: false, error: nil, error_info: nil)
      rescue => e
        # Re-catch the error and show fallback again
        catch_error(e, { component_class: "child component" })
      end
    end

    def render
      if state[:has_error]
        render_fallback
      else
        render_children
      end
    end

    private

    def render_fallback
      if props[:fallback]
        result = props[:fallback].call(__view__, state[:error])
        if result.is_a?(VDOM::VNode)
          result
        else
          div { result.to_s }
        end
      else
        default_fallback
      end
    end

    def default_fallback
      div(class: 'error-boundary-fallback', style: 'padding: 20px; background: #fee; border: 1px solid #f00; border-radius: 4px;') do
        h3(style: 'color: #c00; margin: 0 0 10px 0;') { "Something went wrong" }
        # The message of an exception is not for the users of the
        # application: it is on the console, and on the page only in
        # development.
        if Funicular.env.development? && state[:error]
          div(style: 'font-family: monospace; white-space: pre-wrap; font-size: 12px; color: #600;') do
            "#{state[:error].class}: #{state[:error].message}"
          end
        end
        if Funicular.env.development? && state[:error_info]
          div(style: 'margin-top: 10px; font-size: 11px; color: #666;') do
            "Component: #{state[:error_info][:component_class]}"
          end
        end
      end
    end

    def render_children
      div(class: 'error-boundary-content') do
        children
      end
    end
  end

  # Make ErrorBoundary available at top level
  def self.const_missing(name)
    if name == :ErrorBoundary
      Funicular::ErrorBoundary
    else
      super
    end
  end
end
