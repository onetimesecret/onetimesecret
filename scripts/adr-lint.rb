#!/usr/bin/env ruby
# frozen_string_literal: true

# Compatibility entry point; new callers use `bin/lint adr` (ADR-042).
# ADR-036 names this path as the reference checker, and accepted ADR text
# stays as it was written.
command = File.expand_path('../bin/lint', __dir__)
exec(command, 'adr', *ARGV)
