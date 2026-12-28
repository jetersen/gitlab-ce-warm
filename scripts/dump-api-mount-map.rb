# frozen_string_literal: true

# Introspects the unmodified API::API class and writes config/api_mount_map.json
# mapping URL path prefix buckets to the mounted API::* class names that handle
# them. Used at runtime by patches/lazy_api_mount.rb to load and compile only
# the API modules each request needs.
require 'json'
require File.expand_path('config/environment')

def clean_segment(segment)
  return nil if segment.nil?

  stripped = segment.sub(/\(\.:format\)\z/, '').sub(/\(\.\*\)\z/, '')
  return nil if stripped.empty? || stripped.match?(/[:*({|]/)

  stripped
end

def bucket_keys_for_endpoint(endpoint)
  ns = endpoint.inheritable_setting.namespace_stackable[:namespace].map(&:space).join('/')
  endpoint.options[:path].map do |path|
    full = "/#{ns}/#{path}".gsub(%r{/+}, '/').sub(%r{\A/+}, '').sub(%r{/+\z}, '')
    segs = full.split('/')
    s0 = clean_segment(segs[0])
    if s0.nil?
      '*'
    elsif %w[projects groups namespaces].include?(s0)
      raw1 = segs[1]
      s1 = clean_segment(raw1)
      s2 = clean_segment(segs[2])
      if raw1.nil? || raw1.empty?
        "#{s0}/"
      elsif s1.nil?
        if segs[2].nil? || segs[2].empty?
          "#{s0}/"
        elsif s2.nil?
          "#{s0}/*"
        elsif s0 == 'projects' && %w[repository packages].include?(s2)
          s3 = clean_segment(segs[3])
          if segs[3].nil? || segs[3].empty?
            "projects/#{s2}/"
          elsif s3.nil?
            "projects/#{s2}/*"
          else
            "projects/#{s2}/#{s3}"
          end
        elsif s0 == 'projects' && s2 == 'merge_requests'
          raw3 = segs[3]
          s3 = clean_segment(raw3)
          s4 = clean_segment(segs[4])
          if raw3.nil? || raw3.empty?
            'projects/merge_requests/'
          elsif s3.nil?
            if segs[4].nil? || segs[4].empty?
              'projects/merge_requests/'
            elsif s4.nil?
              'projects/merge_requests/*'
            else
              "projects/merge_requests/#{s4}"
            end
          else
            "projects/merge_requests/#{s3}"
          end
        else
          "#{s0}/#{s2}"
        end
      else
        "#{s0}/#{s1}"
      end
    else
      s0
    end
  end
end

collect_leaves = lambda do |api_class|
  api_class.endpoints.flat_map do |ep|
    if ep.options[:app].respond_to?(:endpoints)
      collect_leaves.call(ep.options[:app])
    else
      [ep]
    end
  end
end

buckets = Hash.new { |h, k| h[k] = [] }
order = {}
idx = 0

API::API.endpoints.each do |top_ep|
  app = top_ep.options[:app]
  next unless app.respond_to?(:endpoints) && app.name

  name = "::#{app.name}"
  order[name] ||= (idx += 1)
  collect_leaves.call(app).flat_map { |ep| bucket_keys_for_endpoint(ep) }.uniq.each do |key|
    buckets[key] << name unless buckets[key].include?(name)
  end
end

# Also capture GrapePathHelpers route metadata so api_v4_*_path helpers work
# without loading or compiling every API::* class.
helpers = {}
Grape::API::Instance.decorated_routes_by_helper_name.each do |helper_name, droutes|
  helpers[helper_name.to_s] = droutes.map do |dr|
    r = dr.route
    entry = { 'path' => r.path, 'version' => r.version }
    entry['as'] = r.options[:as].to_s if r.options[:as]
    entry
  end.uniq
end

out = File.expand_path('config/api_mount_map.json')
File.write(out, JSON.generate({ 'order' => order, 'buckets' => buckets, 'helpers' => helpers }))
puts "Wrote #{order.size} API mounts across #{buckets.size} buckets and #{helpers.size} path helpers to #{out}"
