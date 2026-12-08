-- Prevent a token hash from being reused by more than one invitation.
--
-- Raw tokens are generated outside the database and only their SHA-256
-- digests reach this table. A global uniqueness constraint makes the
-- single-use property explicit even if a caller accidentally reuses a hash.

create unique index staff_invitations_token_hash_uidx
  on public.staff_invitations (token_hash);
