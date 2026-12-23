# frozen_string_literal: true

require_relative "../lib/aspace_helper_methods"
require "spec_helper"

RSpec.describe "connection" do
  before do
    stub_aspace_login
  end

  it "can log in to aspace" do
    aspace_login
  end
end
