-- 0032 — permissions for the administration screens
--
-- console.config already gates the plant's configuration: equipment,
-- parameters, limits, pick lists. Managing PEOPLE is a different authority and
-- gets its own.
--
-- The reason is 21 CFR 11.10(d) and 11.300(a). The person who decides which
-- parameters a boiler records is a process engineer. The person who decides
-- who may sign a record, and whose identity has been verified, is doing
-- something closer to security administration — and in a regulated plant those
-- are usually different people with different training. One permission for
-- both would make that distinction unrepresentable, and a permission model
-- that cannot express the organisation gets worked around.
--
-- console.devices is separate again: registering a tablet and issuing it a
-- token is neither of the above, and it is the permission most likely to be
-- delegated to whoever is standing next to the tablet.

insert into keel.permission (code, category, description) values
  ('console.users', 'ADMIN',
   'Create and deactivate users, assign roles, reset passwords, and record '
   'that an identity has been verified (21 CFR 11.100(b)).'),
  ('console.roles', 'ADMIN',
   'Define roles and the permissions they carry. Separate from managing '
   'people, so that granting somebody a role and inventing a new role are '
   'distinct authorities.'),
  ('console.devices', 'ADMIN',
   'Register a device, issue it a token and revoke one.')
on conflict (code) do nothing;
