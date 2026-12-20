module Citron
  # The client went away. Engines check for it during prefill as well as decode.
  class Cancelled < StandardError; end
end
