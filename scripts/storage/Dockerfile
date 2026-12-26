FROM ruby:3.4.7-slim-bookworm@sha256:3a51cff183b57f8686c370e05fe064598b5ecf93cab52a96beec9700bf37317c
RUN gem install --no-document --conservative activerecord:8.0.4 pg:1.6.2 \
    && ruby -ractive_record -rpg -e 'puts "ActiveRecord #{ActiveRecord::VERSION::STRING}, pg #{PG::VERSION}"'
WORKDIR /project
RUN gem install --no-document --conservative actionpack:8.0.4 railties:8.0.4 \
    && ruby -raction_controller/railtie -e 'puts "Action Pack #{ActionPack::VERSION::STRING}"'
CMD ["ruby", "scripts/storage/check.rb"]
