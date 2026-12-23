Changed
-------

- ``bin/ots domains verify --all`` exits with status 1 when the check raised
  an error for at least one domain. It still checks every domain and prints
  every result first, and the JSON output is unchanged. A domain that is
  unverified is a result, not an error, and leaves the exit status at 0.
  Before, a bulk run exited 0 whatever happened. Review any cron job or
  script that reads this exit status.
