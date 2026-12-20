create index idx_accounts_user_active
  on public.accounts (user_id, is_active);

create index idx_categories_user_type
  on public.categories (user_id, type);

create index idx_transactions_user_occurred_desc
  on public.transactions (user_id, occurred_at desc);

create index idx_transactions_user_type_category
  on public.transactions (user_id, type, category_id);

create index idx_transfers_user_occurred_desc
  on public.transfers (user_id, occurred_at desc);