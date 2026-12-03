# Cancel own jobs: lets the user who started a job cancel it without the
# cancel_job permission. cancel_job (and each job type's own cancel
# permission) still governs cancelling other people's jobs, through core's
# /repositories/:repo_id/jobs/:id/cancel endpoint, which is left untouched.
#
# Owners are not held to the job type's cancel permission (for example
# cancel_importer_job): starting the job already required the matching
# create permission.
class ArchivesSpaceService < Sinatra::Base
  Endpoint.post('/repositories/:repo_id/jobs/:id/cancel_own')
          .description('Cancel a job the current user started')
          .params(['id', :id], ['repo_id', :repo_id])
          .permissions([:view_repository])
          .no_data(true)
          .returns([200, :updated], [403, :access_denied], [404, 'Not found']) do
    unless AppConfig[:jobs_cancelable].to_s == 'true'
      raise AccessDeniedException, 'Jobs cannot be cancelled on this system'
    end

    job = Job.get_or_die(params[:id])
    unless job.owner_id == current_user.id
      raise AccessDeniedException, 'Only the user who started a job can cancel it this way'
    end

    job.cancel!
    updated_response(job)
  end
end
