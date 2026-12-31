# frozen_string_literal: true

# Lets a request declare that it must work with the cache store down
# (lib/cache_failsafe.rb). Outside `CacheFailsafe.during` every store behaves
# exactly as before; inside it, a store operation that raises is a miss.
#
# Prepended once, over the base class every store inherits `read`, `write`,
# `delete`, `exist?` and `fetch` from. Required rather than autoloaded (the
# file is on the autoload_lib ignore list in config/application.rb), so a
# reload in development cannot prepend a second copy.
require_relative "../../lib/cache_failsafe"

ActiveSupport::Cache::Store.prepend(CacheFailsafe::Store)
