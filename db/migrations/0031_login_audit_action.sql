-- 0031 — a successful login is an auditable action too
--
-- 0006 enumerated the audit actions and included LOGIN_FAILED but not LOGIN.
-- That asymmetry is not defensible. 21 CFR 11.10(d) limits system access to
-- authorised individuals, and Annex 11 cl.12 asks for records of who accessed
-- the system — which requires knowing when access was actually granted, not
-- only when it was refused. A trail of nothing but failures cannot answer
-- "who was logged in when this happened".
--
-- The check constraint caught it, which is the constraint doing its job: an
-- enumerated action list means a typo or an unconsidered verb fails loudly at
-- the point of writing rather than quietly becoming a new de facto action
-- nobody agreed to.
--
-- LOGOUT joins it for the same reason. A session that ended is as much part
-- of "who had access" as one that began, and without it an abandoned session
-- is indistinguishable from a closed one.

alter table keel.audit_event drop constraint audit_event_action_check;

alter table keel.audit_event add constraint audit_event_action_check
    check (action in (
        'CREATE','MODIFY','DELETE','VOID','REOPEN',
        'SIGN','UNSIGN','APPROVE','REJECT',
        'EXPORT','PRINT','VIEW_RESTRICTED',
        'AI_QUERY','CONFIG_CHANGE',
        'LOGIN','LOGIN_FAILED','LOGOUT','SIGN_DENIED'));
