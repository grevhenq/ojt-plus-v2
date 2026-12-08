# Dashboard-ready Edge Functions

Copies of `supabase/functions/*` for deploying in the Supabase dashboard editor
(Edge Functions → Deploy a new function → Via Editor), where a function can only
use files inside its own folder. Same code; only the import paths differ
(`./common.ts` instead of `../_shared/common.ts`).

For each folder, create a function with the SAME name and add every file in it,
with the same file names. Then turn OFF "Verify JWT" for the function.

If you deploy with the Supabase CLI instead, use `supabase/functions/` and ignore this folder.
