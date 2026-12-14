module Funicular
  # What the router shows in the place of a page that raised in its render
  # or its mount (see Router#error_page). The layouts stay around it.
  #
  # In development it shows the exception. In the other environments it
  # shows a fixed text: the message of an exception is not for the users
  # of the application. The exception is on the console in both.
  class ErrorPage < Component
    BOX_STYLE = 'padding: 20px; background: #fee; border: 1px solid #f00; border-radius: 4px;'
    TEXT_STYLE = 'font-family: monospace; white-space: pre-wrap; font-size: 12px; color: #600;'

    def render
      error = props[:error]
      if Funicular.env.development? && error
        render_details(error)
      else
        div(class: 'funicular-error-page') do
          p { "Something went wrong." }
          button(onclick: -> { reload }) { "Reload" }
        end
      end
    end

    private

    def render_details(error)
      place = props[:place]
      title = place ? "#{error.class} in #{place}" : error.class.to_s
      div(class: 'funicular-error-page', style: BOX_STYLE) do
        h3(style: 'color: #c00; margin: 0 0 10px 0;') { title }
        div(style: TEXT_STYLE) { error.message.to_s }
        div(style: 'margin-top: 10px; font-size: 11px; color: #666;') { "Page: #{props[:location]}" }
        button(style: 'margin-top: 10px;', onclick: props[:retry]) { "Retry" }
      end
    end

    def reload
      # @type var global: untyped
      global = JS.global
      global.eval("typeof location === 'undefined' ? null : location.reload()")
    end
  end
end
