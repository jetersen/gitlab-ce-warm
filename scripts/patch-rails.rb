# frozen_string_literal: true

# Applies build-time Rails patches to speed up boot and API routing for
# short-lived API test containers.
rails = ARGV.fetch(0)

# 1. Skip Bootsnap compile-cache hit/miss instrumentation (Prometheus is off).
boot_path = "#{rails}/config/boot.rb"
boot = File.read(boot_path)
boot.sub!(/\n  # Record Bootsnap compile cache.*?^  end\n(?=end\s*\z)/m, "\n") ||
  raise('bootsnap instrumentation block not found')
File.write(boot_path, boot)

# 2. Drop the boot-time HTML root-page warmup.
config_ru_path = "#{rails}/config.ru"
config_ru = File.read(config_ru_path)
config_ru.sub!(/^warmup do \|app\|.*?^end\n/m, '') ||
  raise('warmup block not found')
File.write(config_ru_path, config_ru)

# 3. Skip the duplicate /o/:organization_path web UI route pass.
routes_path = "#{rails}/config/routes.rb"
routes = File.read(routes_path)
routes.sub!(/\n    scope\(\n      path: '\/o\/:organization_path'.*?@organization_scoped_routes = false\n    end\n/m, "\n") ||
  raise('organization_path scope not found')
File.write(routes_path, routes)

# 4. Wire API::API to load and compile only the API modules each request needs.
api_path = "#{rails}/lib/api/api.rb"
api = File.read(api_path)
api.sub!(
  /^module API\n  class API < ::API::Base\n/,
  "require '/opt/gitlab/embedded/lib/gitlab-ce-warm/lazy_api_mount'\n\nmodule API\n  class API < ::API::Base\n    extend GitlabCeWarm::LazyApiMount\n"
) || raise('API::API header not found')
v4_count = 0
api.gsub!(/^      mount (::API::[A-Za-z0-9_:]+)$/) do
  v4_count += 1
  "      lazy_mount '#{Regexp.last_match(1)}', :v4"
end
internal_count = 0
api.gsub!(/^    mount (::API::Internal::[A-Za-z0-9_:]+)(.*)$/) do
  internal_count += 1
  "    lazy_mount '#{Regexp.last_match(1)}', :internal#{Regexp.last_match(2)}"
end
api.sub!(
  /\n    route_setting :authorization, skip_granular_token_authorization: :catch_all\n    route :any, '\*path', feature_category: :not_owned do\n      error!\('404 Not Found', 404\)\n    end\n/,
  "\n"
) || raise('API::API catch-all route not found')
raise "unexpected lazy mount counts: v4=#{v4_count} internal=#{internal_count}" unless v4_count >= 200 && internal_count >= 10

File.write(api_path, api)

# 5. Lazy-load unused integration/UI/protocol gems so Bundler.require skips them at boot.
gemfile_path = "#{rails}/Gemfile"
gemfile = File.read(gemfile_path)
lazy_gems = %w[
  google-cloud-storage google-cloud-artifact_registry-v1 google-cloud-compute-v1 googleauth
  webauthn js_routes js_regex kubeclient telesignenterprise rqrcode
  wikicloth rest-client typhoeus faraday-typhoeus icalendar devfile
  gitlab-glaz gitlab_query_language gitlab-orbit-proto gitlab-kas-grpc
]
gem_pattern = Regexp.union(lazy_gems)
gemfile.gsub!(/^(gem 'google-apis-[a-z0-9_]+', [^#\n]*), feature_category:/, '\1, require: false, feature_category:')
gemfile.gsub!(/^(gem '#{gem_pattern}', [^#\n]*), feature_category:/, '\1, require: false, feature_category:')
gemfile.sub!(/^(gem 'gitlab-mail_room', [^\n]*?)require: 'mail_room'/, '\1require: false') ||
  raise('gitlab-mail_room not found')
raise 'too few lazy gems' unless gemfile.scan(/require: false/).size >= 30

File.write(gemfile_path, gemfile)
puts "Patched Rails: v4_mounts=#{v4_count} internal_mounts=#{internal_count}"
