# frozen_string_literal: true

DiscourseExcomPolls::Engine.routes.draw do
  scope "/posts/:post_id", constraints: { post_id: /[1-9][0-9]{0,9}/ }, defaults: { format: :json } do
    get "/" => "motions#show"
    post "/open" => "motions#create"
    post "/ballot" => "motions#ballot"
    post "/cancel" => "motions#cancel"
  end
end
