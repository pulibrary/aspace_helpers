# Cancel own jobs: the staff-interface half. The backend endpoint checks that
# the current user started the job, so any staff user may call this action.
class OwnJobsController < ApplicationController
  set_access_control 'view_repository' => [:cancel]

  def cancel
    job_id = params[:id].to_i
    response = JSONModel::HTTP.post_form(cancel_own_path(job_id))

    if response.code == '200'
      flash[:success] = t('own_jobs.messages.canceled')
    else
      flash[:error] = t('own_jobs.messages.not_canceled')
      Rails.logger.error("own_jobs: cancelling job #{job_id} failed: #{response.code} #{response.body}")
    end

    # Fixed internal route with an integer id, so not an open redirect.
    # nosemgrep: ruby.rails.security.audit.xss.avoid-redirect.avoid-redirect
    redirect_to controller: :jobs, action: :show, id: job_id
  end

  private

  def cancel_own_path(job_id)
    "/repositories/#{session[:repo_id]}/jobs/#{job_id}/cancel_own"
  end
end
