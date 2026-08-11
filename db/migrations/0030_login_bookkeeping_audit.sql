-- 0030 — the login counter is not a change to a person's record
--
-- keel.audit_capture() refuses any write it cannot attribute: app.actor_id
-- must be set or the write is rejected (0007). That rule is right almost
-- everywhere and CIRCULAR at the login boundary — keel.record_login_attempt()
-- has to touch failed_login_count and locked_until before anyone knows who,
-- or whether, the actor is. A failed attempt against a username that does not
-- exist has no actor at all, and never will.
--
-- Exactly the same shape as device_token in 0026, and the resolution is the
-- same: do not fabricate an actor, and do not stop auditing the table. Notice
-- instead that a failed-login counter is not record content. It is a
-- rate-limiting counter, and record_login_attempt() already writes its own
-- LOGIN / LOGIN_FAILED audit event carrying the actor, the username
-- attempted, the resulting count and the lockout state. Letting the generic
-- trigger fire as well would file a second, worse row implying a person had
-- edited a user record, which is not what happened.
--
-- Everything that changes what an account can do stays audited: the password
-- hash, the printed name, the username, activation, identity verification,
-- the e-signature policy acceptance. Those are the 21 CFR 11.10(d) and
-- 11.100(b) facts. A wrong-password counter is not one of them.

drop trigger if exists audit_app_user on keel.app_user;

create trigger audit_app_user_write
    after insert or delete on keel.app_user
    for each row execute function keel.audit_capture();

-- Fire unless the ONLY things that moved were the two bookkeeping columns.
--
-- Written as a whole-row comparison with those columns removed rather than as
-- a list of the columns that do matter. The difference is not style: a list
-- has to be revisited every time a column is added to app_user, and the
-- failure mode of forgetting is a column that silently stops being audited.
-- Subtracting the two known-uninteresting keys fails the other way — a new
-- column is audited by default, which is the direction a compliance control
-- should fail in.
create trigger audit_app_user_update
    after update on keel.app_user
    for each row
    when ((to_jsonb(old) - 'failed_login_count' - 'locked_until')
       is distinct from
          (to_jsonb(new) - 'failed_login_count' - 'locked_until'))
    execute function keel.audit_capture();
