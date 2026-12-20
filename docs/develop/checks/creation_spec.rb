# frozen_string_literal: true

require_relative 'creation_shared'

RSpec.describe 'Default creation parameters on mounted routes', type: :integration do
  include_examples 'creation parameters on mounted routes', 'creation.json', 'creation-variants.json'
end
