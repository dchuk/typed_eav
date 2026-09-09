# syntax=docker/dockerfile:1

FROM ruby:3.4.4-bookworm

WORKDIR /workspace

COPY . /workspace

RUN gem install bundler -v 4.0.16 --no-document \
  && bundle _4.0.16_ config set --local path /usr/local/bundle \
  && bundle _4.0.16_ config set --local without development:test \
  && BUNDLE_GEMFILE=/workspace/bench/comparison/Gemfile bundle _4.0.16_ install --jobs 4 --retry 3

ENV BUNDLE_GEMFILE=/workspace/bench/comparison/Gemfile

ENTRYPOINT ["bundle", "_4.0.16_", "exec", "ruby", "bench/comparison/run.rb"]
