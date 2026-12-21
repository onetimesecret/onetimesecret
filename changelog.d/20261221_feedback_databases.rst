Fixed
-----

- Feedback cleanup now counts messages in the default database once
  and removes legacy feedback from DB 11. If you ran the migration
  before upgrading, preview it again to check for missed data. See the
  manual cleanup instructions in ``20261129_01_remove_feedback_data.rb``.
