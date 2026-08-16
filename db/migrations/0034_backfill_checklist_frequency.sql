-- Frequency was added with a safe DAILY default in 0033. Historical template
-- records are audited and therefore must not be rewritten by a migration with
-- no human actor. Administrators can set a chosen frequency when creating new
-- checklists; existing ones retain DAILY until deliberately revised.
\set ON_ERROR_STOP on