module Funicular
  # What the router shows for a path that no route matches, when the
  # application did not set a page of its own (see Router#not_found).
  #
  # In development it shows the path and the routes of the router: the
  # usual cause is a path that is not spelled as its route. In the other
  # environments it shows a fixed text.
  class NotFoundPage < Component
    BOX_STYLE = 'padding: 20px; background: #f5f5f5; border: 1px solid #999; border-radius: 4px;'
    TEXT_STYLE = 'font-family: monospace; white-space: pre-wrap; font-size: 12px; color: #333;'

    def render
      if Funicular.env.development?
        render_details
      else
        div(class: 'funicular-not-found-page', style: BOX_STYLE) do
          p(style: 'color: #333; margin: 0;') { "Page not found." }
        end
      end
    end

    private

    def render_details
      div(class: 'funicular-not-found-page', style: BOX_STYLE) do
        h3(style: 'color: #333; margin: 0 0 10px 0;') { "No route matches #{props[:location]}" }
        div(style: TEXT_STYLE) { route_lines.join("\n") }
        div(style: 'margin-top: 10px; font-size: 11px; color: #666;') do
          "Set a page of your own with router.not_found(MyPage)."
        end
      end
    end

    # The routes of the application, one line each.
    def route_lines
      router = runtime.router || Funicular.router
      return ["(no router)"] unless router
      lines = ["Routes:"]
      router.routes.each do |route|
        lines << "  #{route[:path]}  #{route[:component]}"
      end
      lines
    end
  end
end
