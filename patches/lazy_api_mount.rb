# frozen_string_literal: true

require 'json'

# Loads and compiles only the Grape API modules matching each incoming request's
# URL prefix instead of loading all ~240 API classes at boot and compiling all
# ~1,600 routes on the first API request.
#
# scripts/capture-state.sh generates config/api_mount_map.json from the
# unmodified API::API class. Dockerfile rewrites `mount ::API::*` calls in
# lib/api/api.rb to `lazy_mount '::API::*'` and moves the catch-all 404 route
# to the fallback path below.
module GitlabCeWarm
  # Lightweight route stub with just the attributes GrapePathHelpers::DecoratedRoute reads.
  StubRoute = Struct.new(:path, :version, :options, :namespace, :request_method)

  def self.mount_map
    @mount_map ||= JSON.parse(File.read(LazyApiMount::MAP_PATH))
  end

  module LazyPathHelpers
    def decorated_routes_by_helper_name
      @lazy_decorated_routes ||= begin
        helpers = GitlabCeWarm.mount_map.fetch('helpers')
        Hash.new do |cache, key|
          entries = helpers[key.to_s]
          if entries
            cache[key] = entries.map do |e|
              opts = {}
              opts[:as] = e['as'].to_sym if e['as']
              opts[:version] = e['version'] if e['version']
              GrapePathHelpers::DecoratedRoute.new(StubRoute.new(e['path'], e['version'], opts, nil, nil))
            end
          end
        end
      end
    end
  end

  module LazyApiMount
    MAP_PATH = '/opt/gitlab/embedded/service/gitlab-rails/config/api_mount_map.json'
    LAZY_MOUNT_LOCK = Mutex.new

    def lazy_mount(class_name, scope = :v4)
      @lazy_all_mounts ||= []
      @lazy_v4_mounts ||= {}
      @lazy_all_mounts << [class_name, scope]
      @lazy_v4_mounts[class_name] = true if scope == :v4
    end

    def call(env)
      path = Grape::Router.normalize_path(env[Rack::PATH_INFO])
      classes = classes_for_path(path)
      if classes && !classes.empty?
        status, headers, body = router_for(classes).call(env)
        if headers['X-Cascade'] != 'pass'
          unless cascade_enabled?
            headers = Grape::Util::Header.new.merge(headers)
            headers.delete('X-Cascade')
          end
          return [status, headers, body]
        end
        body.close if body.respond_to?(:close)
      end

      ensure_all_mounted!
      super
    end

    def compile!
      ensure_all_mounted!
      super
    end

    def routes
      ensure_all_mounted!
      super
    end

    def recognize_path(path)
      ensure_all_mounted!
      super
    end

    private

    def lazy_mount_map
      GitlabCeWarm.mount_map
    end

    def cascade_enabled?
      ns = inheritable_setting.namespace_inheritable
      return ns[:cascade] if ns.key?(:cascade)
      return ns[:version_options][:cascade] if ns[:version_options]&.key?(:cascade)

      true
    end

    def segment_variants(seg)
      return [] if seg.nil? || seg.empty?

      if seg.include?('.')
        [seg, seg.split('.', 2).first].uniq
      else
        [seg]
      end
    end

    def classes_for_path(path)
      match = path.match(%r{\A/api/v4(?:/(.*))?\z})
      return nil unless match

      rest = match[1]
      segs = rest ? rest.split('/') : []
      s0, s1, s2, s3, s4 = segs

      keys = if s0.nil? || s0.empty?
               ['*']
             elsif %w[projects groups namespaces].include?(s0)
               if s1.nil? || s1.empty?
                 ["#{s0}/", "#{s0}/*", '*']
               elsif s2.nil? || s2.empty?
                 [*segment_variants(s1).map { |x| "#{s0}/#{x}" }, "#{s0}/", "#{s0}/*", '*']
               elsif s0 == 'projects' && %w[repository packages].include?(s2)
                 if s3.nil? || s3.empty?
                   ["projects/#{s2}/", "projects/#{s2}/*", 'projects/*', '*']
                 else
                   [
                     *segment_variants(s3).map { |x| "projects/#{s2}/#{x}" },
                     "projects/#{s2}/",
                     "projects/#{s2}/*",
                     'projects/*',
                     '*'
                   ]
                 end
               elsif s0 == 'projects' && s2 == 'merge_requests'
                 if s3.nil? || s3.empty?
                   ['projects/merge_requests/', 'projects/merge_requests/*', 'projects/*', '*']
                 elsif s4.nil? || s4.empty?
                   [
                     *segment_variants(s3).map { |x| "projects/merge_requests/#{x}" },
                     'projects/merge_requests/',
                     'projects/merge_requests/*',
                     'projects/*',
                     '*'
                   ]
                 else
                   [
                     *segment_variants(s4).map { |x| "projects/merge_requests/#{x}" },
                     *segment_variants(s3).map { |x| "projects/merge_requests/#{x}" },
                     'projects/merge_requests/*',
                     'projects/*',
                     '*'
                   ]
                 end
               else
                 [
                   *segment_variants(s2).map { |x| "#{s0}/#{x}" },
                   *segment_variants(s1).map { |x| "#{s0}/#{x}" },
                   "#{s0}/*",
                   '*'
                 ]
               end
             else
               [*segment_variants(s0), '*']
             end

      map = lazy_mount_map
      buckets = map['buckets']
      order = map['order']

      matched = []
      keys.each do |k|
        list = buckets[k]
        matched.concat(list) if list
      end
      return nil if matched.empty?

      matched.uniq!
      matched.sort_by! { |name| order[name] || 999_999 }
      matched
    end

    def router_for(class_names)
      @lazy_routers ||= {}
      cached = @lazy_routers[class_names]
      return cached if cached

      LAZY_MOUNT_LOCK.synchronize do
        cached = @lazy_routers[class_names]
        return cached if cached

        eps = class_names.flat_map { |name| mount_once(name) }
        router = build_router(eps)
        @lazy_routers[class_names] = router
      end
    end

    def mount_once(class_name)
      @mounted_endpoints ||= {}
      return @mounted_endpoints[class_name] if @mounted_endpoints.key?(class_name)

      klass = Object.const_get(class_name)
      before_len = endpoints.size
      if @lazy_v4_mounts&.[](class_name)
        namespace do
          after do
            ::Users::ActivityService.new(author: @current_user, project: @project, namespace: @group).execute
          end
          mount klass
        end
      else
        mount klass
      end
      @mounted_endpoints[class_name] = endpoints[before_len..]
    end

    def build_router(eps)
      router = Grape::Router.new
      eps.each { |ep| ep.mount_in(router) }

      # Register HEAD/OPTIONS/405 greedy routes from already-compiled routes
      # without triggering a second Mustermann compilation pass.
      all_routes = eps.flat_map(&:routes)
      ns_inh = inheritable_setting.namespace_inheritable
      all_routes.group_by(&:pattern_regexp).each_value do |routes|
        next if routes.any? { |route| route.request_method == '*' }

        last_route = routes.last
        allowed_methods = routes.map(&:request_method)
        allowed_methods |= [Rack::HEAD] if !ns_inh[:do_not_route_head] && allowed_methods.include?(Rack::GET)

        allow_header = ns_inh[:do_not_route_options] ? allowed_methods : [Rack::OPTIONS] | allowed_methods
        last_route.app.options[:options_route_enabled] = true unless ns_inh[:do_not_route_options] || allowed_methods.include?(Rack::OPTIONS)

        greedy_route = Grape::Router::GreedyRoute.new(last_route.pattern, endpoint: last_route.app, allow_header:)
        router.associate_routes(greedy_route)
      end

      router.compile!
      router.freeze
    end

    def ensure_all_mounted!
      return if @all_lazy_mounted

      LAZY_MOUNT_LOCK.synchronize do
        return if @all_lazy_mounted

        (@lazy_all_mounts || []).each do |class_name, _scope|
          mount_once(class_name)
        end
        route_setting :authorization, skip_granular_token_authorization: :catch_all
        route :any, '*path', feature_category: :not_owned do
          error!('404 Not Found', 404)
        end
        @all_lazy_mounted = true
      end
    end
  end
end

Grape::API::Instance.singleton_class.prepend(GitlabCeWarm::LazyPathHelpers)
