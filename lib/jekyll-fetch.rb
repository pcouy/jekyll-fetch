# frozen_string_literal: true

require_relative 'jekyll-fetch/version'
require 'liquid'
require 'json'
require 'net/https'

module Jekyll
  # Filters for transforming URL strings into the content at the URL
  module JekyllFetch
    CONFIG = {
      'default_github_branch' => 'main'
    }.freeze
    class Error < StandardError; end

    # Helper functions for HTTP requests
    class Utils
      class << self
        def fetch(uri_str, limit = 10)
          raise ArgumentError, 'Max retries reached' if limit.zero?

          begin
            unsafe_fetch(uri_str, limit)
          rescue Errno::ECONNREFUSED
            Jekyll.logger.warn "Connection refused for #{uri_str}, retrying in 2s..."
            sleep 2
            Jekyll.logger.warn "Retrying (#{limit - 1} tries left)"
            fetch(uri_str, limit - 1)
          end
        end

        def fetch_json(uri_str, limit = 10)
          JSON.parse(fetch(uri_str, limit))
        end

        def config
          @config ||= CONFIG.merge(JEKYLL_SITE.config['fetch'] || {})
        end

        private

        def unsafe_fetch(uri_str, limit)
          raise ArgumentError, 'Max retries reached' if limit.zero?

          response_to_body(
            uri_to_response(uri_str), limit - 1
          )
        end

        def uri_to_response(uri_str)
          url = URI.parse(uri_str)
          req = Net::HTTP::Get.new(url, { 'User-Agent' => 'Mozilla/5.0 (etc...)' })
          Net::HTTP.start(url.host, url.port, use_ssl: true) { |http| http.request(req) }
        end

        def response_to_body(response, limit)
          case response
          when Net::HTTPSuccess     then response.body.force_encoding('UTF-8')
          when Net::HTTPRedirection then fetch(response['location'], limit)
          else
            response.error!
          end
        end
      end
    end

    def fetch(uri_str, limit = 10)
      raise ArgumentError, 'HTTP redirect too deep' if limit.zero?

      Jekyll.logger.debug "fetch(#{uri_str})"
      Utils.fetch(uri_str, limit)
    end


    def github_url(repo)
      "https://github.com/#{repo}"
    end

    def github_readme(repo, branch = nil)
      branch ||= Utils.config['default_github_branch']
      Jekyll.logger.debug "github_readme(#{repo}, #{branch})"
      github_file repo, 'README.md', branch
    end

    def github_file(repo, file, branch = nil)
      branch ||= Utils.config['default_github_branch']
      Jekyll.logger.debug "github_file(#{repo}, #{file}, #{branch})"
      fetch "#{github_url(repo)}/raw/#{branch}/#{file}"
    end

    class LemmyComments
      PAGE_LIMIT = 50
      MAX_PAGES = 200 # safety cap against runaway loops

      class << self
        def tree(uri_str)
          build_tree(fetch_all(uri_str))
        end

        private

        def fetch_all(uri_str)
          seen = {}
          (1..MAX_PAGES).each do |page|
            comments = Utils.fetch_json(page_url(uri_str, page))['comments'] || []
            new_comments = comments.reject { |cv| seen.key?(cv['comment']['id']) }
            break if new_comments.empty? # empty page, or a page with nothing new

            new_comments.each { |cv| seen[cv['comment']['id']] = cv }
          end
          seen.values
        end

        def page_url(uri_str, page)
          uri = URI.parse(uri_str)
          params = URI.decode_www_form(uri.query || '').to_h
          params['limit'] ||= PAGE_LIMIT.to_s
          params['page'] = page.to_s
          uri.query = URI.encode_www_form(params)
          uri.to_s
        end

        def build_tree(comment_views)
          nodes = comment_views.to_h do |cv|
            [cv['comment']['id'], cv.merge('replies' => [])]
          end

          roots = []
          nodes.each_value do |node|
            ids = node['comment']['path'].split('.').map(&:to_i)
            parent = ids.length > 2 ? nodes[ids[-2]] : nil
            (parent ? parent['replies'] : roots) << node
          end

          roots.each { |root| annotate_and_sort(root) }
          sort_nodes(roots)
        end

        # Post-order: sets 'cumulative_upvotes' on each node and sorts its replies
        def annotate_and_sort(node)
          node['replies'].each { |child| annotate_and_sort(child) }
          node['replies'] = sort_nodes(node['replies'])
          node['cumulative_upvotes'] =
            node['counts']['upvotes'].to_i +
            node['replies'].sum { |child| child['cumulative_upvotes'] }
        end

        def sort_nodes(nodes)
          nodes.sort_by { |n| [-(n['cumulative_upvotes'] || 0), n['comment']['id']] }
        end
      end
    end

    # Takes a Lemmy /api/v3/comment/list URL and returns the full comment tree
    # across all pages, with each level sorted by cumulative upvotes
    # (the comment's own upvotes plus those of all its descendants).
    def lemmy_comment_tree(uri_str)
      Jekyll.logger.debug "lemmy_comment_tree(#{uri_str})"
      LemmyComments.tree(uri_str)
    end

  end
end

Liquid::Template.register_filter(Jekyll::JekyllFetch)

Jekyll::Hooks.register :site, :after_init do |site|
  Jekyll::JekyllFetch::JEKYLL_SITE = site
end
