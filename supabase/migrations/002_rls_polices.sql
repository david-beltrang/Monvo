-- Activar RLS en todas las tablas
alter table public.accounts enable row level security;
alter table public.categories enable row level security;
alter table public.transactions enable row level security;
alter table public.transfers enable row level security;
alter table public.budget_thresholds enable row level security;

-- Políticas por propietario (auth.uid())
create policy "accounts_owner_all"
  on public.accounts for all
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);

create policy "categories_owner_all"
  on public.categories for all
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);

create policy "transactions_owner_all"
  on public.transactions for all
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);

create policy "transfers_owner_all"
  on public.transfers for all
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);

create policy "budget_thresholds_owner_all"
  on public.budget_thresholds for all
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);

-- Evitar que una transacción apunte a cuenta o categoría de otro usuario
create or replace function public.enforce_transaction_ownership()
returns trigger
language plpgsql
as $$
declare
  acc_owner uuid;
  cat_owner uuid;
begin
  select user_id into acc_owner from public.accounts where id = new.account_id;
  select user_id into cat_owner from public.categories where id = new.category_id;

  if acc_owner is distinct from new.user_id or cat_owner is distinct from new.user_id then
    raise exception 'Account or category does not belong to user %', new.user_id;
  end if;

  return new;
end;
$$;

create trigger trg_transactions_ownership
  before insert or update on public.transactions
  for each row execute function public.enforce_transaction_ownership();

-- Evitar transferencias cruzadas entre cuentas de distintos usuarios
create or replace function public.enforce_transfer_ownership()
returns trigger
language plpgsql
as $$
declare
  from_owner uuid;
  to_owner uuid;
begin
  select user_id into from_owner from public.accounts where id = new.from_account_id;
  select user_id into to_owner from public.accounts where id = new.to_account_id;

  if from_owner is distinct from new.user_id or to_owner is distinct from new.user_id then
    raise exception 'Transfer accounts must belong to user %', new.user_id;
  end if;

  return new;
end;
$$;

create trigger trg_transfers_ownership
  before insert or update on public.transfers
  for each row execute function public.enforce_transfer_ownership();