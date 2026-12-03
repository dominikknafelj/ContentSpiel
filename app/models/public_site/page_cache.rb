# A public page's whole HTML, kept in the cache store under the parts of its
# ETag (`PagesController#public_etag_parts`) plus the address it was asked at,
# so the page is drawn once per change and every visit after is one read.
#
# WHAT IS STORED: the body of a rendered `:found` answer, for a request with
# no search. The ETag's parts are everything the body is built from (the
# record's copy, the content version, the settings row, the deployed revision,
# the theme and its stylesheet, the year, the site's origin when no address is
# set), so a change to any of them is another key and the old entry is never
# asked for again: nothing is deleted, an entry that is not asked for again
# ages out after `KEEP_FOR`. The path and format are in the key as well,
# because the ETag names the record and not the address it was asked at: the
# language is part of the path the controller hands over, and the same record
# at a second address (a post under two listing pages) is two bodies.
#
# WHY IT IS SAFE TO SHARE: a public page is the same answer for every visitor
# (`PublicSite::SharedCache`): the public wall reads no session, and the
# request's query, which an unrelated parameter or a search may carry, is not
# in the key. A search is the visitor's own, is rendered with no `stale?` and
# never reaches this cache.
#
# WHAT IS NEVER STORED: a search, a 404, a redirect (the controller asks the
# cache only after `stale?`, for a page it is about to render), a preview (it
# is another controller), and a page whose Code block ran out of the request's
# time and was left uncoloured (`CodeHighlight.late?`): the next request draws
# it coloured, and a stored plain one would be served for as long as the key
# lives; nor a page drawn for a request with a Content-Security-Policy nonce
# generator, whose nonce would be served to every visitor after.
#
# ONLY WHILE CACHING IS ON: the controller reads and writes here only when
# its `perform_caching` is true (production; development after `bin/rails
# dev:cache`). The key holds no template digest (`stale?` adds one to the
# ETag; this key does not), so in development, whose memory store outlives an
# edited template, the store would serve the page drawn before the edit.
#
# WHY A DAY: the key moves with every change, so the lifetime bounds only how
# long an entry nobody asks for again stays in the store.
module PublicSite
  module PageCache
    KEEP_FOR = 1.day

    # The ETag's parts with the address and the format: `Rails.cache`
    # expands the array into one key (a record by its `cache_key`).
    def self.key(etag_parts, path:, format:) = [ "page", *etag_parts, path, format.to_s ]

    def self.read(key) = Rails.cache.read(key)

    def self.write(key, body) = Rails.cache.write(key, body, expires_in: KEEP_FOR)
  end
end
