# manage_user_access

An ArchivesSpace plugin for managing staff access from a single page. 

## Access grid

Lets system administrators set a user's group memberships in every
repository from one page, instead of switching repositories and editing
groups one repository at a time.

- Adds **System → Manage Active Users** (visible to users with
  `administer_system`)
- Lists active users
- Hovering over a group header shows what that group adds to the
  group below it.
- One group per repository (radio buttons), plus "none" to remove access
- A **Group permissions** link (opens in a new tab) shows a reference table

## New feature: cancel own jobs

Lets the user who started a background job cancel it, without the
`cancel_job` permission (because `cancel_job`
lets you cancel every job in the repository, and without it you can't cancel
even your own).

### Technical details

- Adds a backend endpoint, `POST /repositories/:repo_id/jobs/:id/cancel_own`,
  that cancels a queued or running job only if the current user started it.
  (Like core, it respects `AppConfig[:jobs_cancelable]`.)
- Overrides core's `jobs/_toolbar`: users who may cancel any job get
  core's Cancel button as before. Anyone else sees a Cancel button only on
  their own jobs.

### Maintenance

The `jobs/_toolbar` override is a copy of the ArchivesSpace 4.2.1 with
the owner check added. After upgrading ArchivesSpace, compare it with the new
core version.

## Installation

1. Copy `manage_user_access` into
   your ArchivesSpace `plugins/` directory.
2. Add `'manage_user_access'` to `AppConfig[:plugins]` in `config/config.rb`.
3. Restart ArchivesSpace.
