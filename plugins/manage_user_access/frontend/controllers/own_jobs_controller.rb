# Cancel own jobs: the staff-interface half. The backend endpoint checks that
# the current user started the job, so any staff user may call this action.
class OwnJobsController < ApplicationController
  set_access_control 'view_repository' => [:cancel]

  def cancel
    response = JSONModel::HTTP.post_form(cancel_own_path)

    if response.code == '200'
      flash[:success] = t('own_jobs.messages.canceled')
    else
      flash[:error] = t('own_jobs.messages.not_canceled')
      Rails.logger.error("own_jobs: cancelling job #{params[:id]} failed: #{response.code} #{response.body}")
    end

    redirect_to controller: :jobs, action: :show, id: params[:id]
  end

  private

  def cancel_own_path
    "/repositories/#{session[:repo_id]}/jobs/#{params[:id].to_i}/cancel_own"
  end
end
