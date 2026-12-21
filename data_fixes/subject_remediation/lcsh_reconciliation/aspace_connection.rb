# frozen_string_literal: true

require 'uri'

# Shared connection for the reconciliation scripts.
#
# `aspace_staging_login` reads ASPACE_STAGING_URL, which per README:57 is "only set
# in staging and dev environments" -- i.e. on the servers. On a local machine the
# convention is the other way round: authenticate-staging.sh points ASPACE_URL at
# staging and you source whichever file you mean. So we bridge the two, then verify
# the result really is staging before handing back a client.
#
# The check matters because stage 5 writes. Sourcing authenticate-production.sh and
# running with ENVIRONMENT = :staging would otherwise sail straight into production
# with a reassuring "staging" in the log.
module ASpaceConnection
  class WrongEnvironment < StandardError; end

  ENVIRONMENTS = %i[staging production].freeze

  # Shared service accounts. Edits made through them cannot be traced to a person --
  # authenticate-production.sh logs in as alma_admin, and the 2026-10-09 production
  # run went out under it before this check existed. Log in as yourself instead.
  SERVICE_ACCOUNTS = %w[alma_admin admin].freeze

  module_function

  def verify_personal_account!(user)
    if user.to_s.strip.empty?
      raise WrongEnvironment, 'ASPACE_USER is not set; export your own ArchivesSpace username and password.'
    end
    return unless SERVICE_ACCOUNTS.include?(user.to_s.strip.downcase)

    raise WrongEnvironment,
          "ASPACE_USER is the service account #{user.inspect}. Edits would be attributed to it rather than to " \
          'you. Load your own account from ~/.bash_profile and do not source authenticate-production.sh.'
  end

  # The one switch for the whole pipeline: LCSH_ENVIRONMENT=staging|production. It
  # replaces a constant hardcoded in seven scripts, where missing one sent part of a
  # run to the wrong instance. There is deliberately no default -- an unset variable
  # stops the run rather than guessing.
  def environment
    value = ENV.fetch('LCSH_ENVIRONMENT', '').strip.downcase.to_sym
    return value if ENVIRONMENTS.include?(value)

    raise WrongEnvironment,
          "Set LCSH_ENVIRONMENT to staging or production (got #{ENV['LCSH_ENVIRONMENT'].inspect}), e.g. " \
          'LCSH_ENVIRONMENT=staging bundle exec ruby get_subjects_full.rb'
  end

  # Logs in and RETURNS THE CLIENT. The login helpers in helper_methods.rb set an
  # @client instance variable as a side effect, but called from in here that lands on
  # this module rather than on the caller, where paginate_endpoint and friends look
  # for it. So callers must assign: @client = ASpaceConnection.connect(ENVIRONMENT).
  #
  # Raises if :staging was requested but the resolved host does not look like staging.
  def connect(environment)
    verify_personal_account!(ENV.fetch('ASPACE_USER', nil))
    client =
      case environment
      when :staging
        ENV['ASPACE_STAGING_URL'] ||= ENV.fetch('ASPACE_URL', nil)
        uri = ENV.fetch('ASPACE_STAGING_URL', nil)
        verify_staging!(uri)
        aspace_staging_login
      when :production
        uri = ENV.fetch('ASPACE_URL', nil)
        verify_production!(uri)
        aspace_login
      else
        raise ArgumentError, "unknown environment #{environment.inspect}"
      end

    puts "Connected to #{URI.parse(uri).host} (environment: #{environment})"
    client
  end

  def verify_staging!(uri)
    if uri.to_s.empty?
      raise WrongEnvironment,
            'Neither ASPACE_STAGING_URL nor ASPACE_URL is set; load them from ~/.bash_profile first.'
    end

    host = URI.parse(uri).host.to_s
    return if host.include?('staging')

    raise WrongEnvironment,
          "ENVIRONMENT is :staging but the resolved host is #{host.inspect}, which does not look " \
          'like staging. Refusing to continue -- check ASPACE_STAGING_URL, or set LCSH_ENVIRONMENT ' \
          'to :production if that is what you meant.'
  end

  # The other direction: a production run that resolves to staging would "succeed"
  # against the wrong data, and the run's snapshot and logs would describe staging.
  def verify_production!(uri)
    raise WrongEnvironment, 'ASPACE_URL is not set; load it from ~/.bash_profile' if uri.to_s.empty?

    host = URI.parse(uri).host.to_s
    return unless host.include?('staging')

    raise WrongEnvironment,
          "LCSH_ENVIRONMENT is production but the resolved host is #{host.inspect}. Refusing to " \
          'continue -- check ASPACE_URL, or set LCSH_ENVIRONMENT=staging.'
  end
end
