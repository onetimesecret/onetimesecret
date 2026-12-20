# frozen_string_literal: true

require_relative 'creation_shared'

RSpec.describe 'Mixed and nested generation options', type: :integration do
  include_examples 'creation parameters on mounted routes', 'creation-options.json'
end
