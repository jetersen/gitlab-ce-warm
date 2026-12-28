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

# 3. Skip the duplicate /o/:organization_path pass and unused web-UI-only route draws.
routes_path = "#{rails}/config/routes.rb"
routes = File.read(routes_path)
routes.sub!(/\n    scope\(\n      path: '\/o\/:organization_path'.*?@organization_scoped_routes = false\n    end\n/m, "\n") ||
  raise('organization_path scope not found')
# Keep `help` drawn: Sidekiq's CreatePipelineWorker formats missing-CI errors via help_page_url.
unused_draws = %w[
  development jira_connect profile user_settings autocomplete feature_library
  activity_pub device_auth sidekiq google_api import explore admin dashboard
]
removed_draws = 0
unused_draws.each do |name|
  removed_draws += 1 if routes.sub!(/^\s*draw(?:_all)? :#{name}\n/, '')
end
raise "unexpected removed web route draws: #{removed_draws}" unless removed_draws >= 12

File.write(routes_path, routes)

# 4. Make InternalEvents.track_event a no-op so test requests never glob/parse
# 1,000+ YAML event definitions just to discard analytics telemetry.
ie_path = "#{rails}/lib/gitlab/internal_events.rb"
ie = File.read(ie_path)
ie.sub!(
  /^(      def track_event\(event_name, category: nil, additional_properties: \{\}, \*\*kwargs\)\n)/,
  "\\1        return nil\n"
) || raise('InternalEvents.track_event not found')
File.write(ie_path, ie)

# 5. Wire API::API to load and compile only the API modules each request needs.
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

# 6. Lazy-load unused integration/UI/auth/cloud gems so Bundler.require skips them at boot.
gemfile_path = "#{rails}/Gemfile"
gemfile = File.read(gemfile_path)
lazy_gems = %w[
  google-cloud-storage google-cloud-artifact_registry-v1 google-cloud-compute-v1 googleauth
  webauthn js-routes js_regex kubeclient telesignenterprise rqrcode
  wikicloth rest-client typhoeus faraday-typhoeus icalendar devfile
  gitlab-glaz gitlab_query_language gitlab-orbit-proto gitlab-kas-grpc
  error_tracking_open_api hamlit vite_rails cssbundling-rails
  ruby-saml omniauth-saml omniauth-auth0 omniauth-alicloud omniauth-github
  omniauth-gitlab omniauth-google-oauth2 omniauth-oauth2-generic
  omniauth_crowd omniauth_openid_connect omniauth-salesforce
  omniauth-atlassian-oauth2
  fog-aws fog-aliyun aws-sdk-core aws-sdk-cloudformation aws-sdk-s3
  elasticsearch-model elasticsearch-api
]
gem_pattern = Regexp.union(lazy_gems)
gemfile.gsub!(/^(gem ['"]google-apis-[a-z0-9_]+['"], [^#\n]*), feature_category:/, '\1, require: false, feature_category:')
gemfile.gsub!(/^(gem ['"]#{gem_pattern}['"], [^#\n]*), feature_category:/, '\1, require: false, feature_category:')
# ApplicationSetting relies on UrlValidator from validate_url (a transitive dep of openid_connect).
gemfile.sub!(/^(gem 'openid_connect', [^#\n]*), feature_category:/, '\1, require: \'validate_url\', feature_category:') ||
  raise('openid_connect not found')

# Gems that already declare a custom `require: '...'` (including multi-line entries).
custom_require_gems = [
  ['gitlab-mail_room', "require: 'mail_room'"],
  ['omniauth-shibboleth-redux', "require: 'omniauth-shibboleth'"],
  ['omniauth-azure-activedirectory-v2', "require: 'omniauth/strategies/azure_activedirectory_v2'"],
  ['fog-google', "require: 'fog/google'"],
  ['gitlab-fog-azure-rm', "require: 'fog/azurerm'"],
  ['elasticsearch-rails', "require: 'elasticsearch/rails/instrumentation'"]
]
custom_require_gems.each do |name, req|
  gemfile.sub!(/^(gem ['"]#{Regexp.escape(name)}['"][^\n]*(?:\n  [^\n]*)?)#{Regexp.escape(req)}/, '\1require: false') ||
    raise("#{name} custom require not found")
end

lazy_count = gemfile.scan(/require: false/).size
raise "too few lazy gems: #{lazy_count}" unless lazy_count >= 60

File.write(gemfile_path, gemfile)

# 7. Skip SAML default option assignment in 1_settings.rb since omniauth-saml is lazy-loaded.
settings_path = "#{rails}/config/initializers/1_settings.rb"
settings = File.read(settings_path)
settings.sub!(/^OmniAuth::Strategies::SAML\.default_options\[.*\n/, '') ||
  raise('SAML default_options line not found in 1_settings.rb')
File.write(settings_path, settings)

puts "Patched Rails: v4_mounts=#{v4_count} internal_mounts=#{internal_count} removed_draws=#{removed_draws} lazy_gems=#{lazy_count}"
