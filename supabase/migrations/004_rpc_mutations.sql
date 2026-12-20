-- =========================================================
-- 1. AGREGAR TRANSACCIÓN (IDEMPOTENTE + ATÓMICA + UMBRAL)
-- =========================================================
create or replace function public.rpc_add_transaction(
  p_idempotency_key uuid,
  p_account_id uuid,
  p_category_id uuid,
  p_title text,
  p_type public.tx_type,
  p_amount_cop bigint,
  p_occurred_at timestamptz
)
returns jsonb
language plpgsql
security invoker
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_existing public.transactions%rowtype;
  v_inserted public.transactions%rowtype;
  v_delta bigint;
  v_new_balance bigint;
  v_spent_month bigint := 0;
  v_limit bigint;
  v_warn_pct int;
  v_threshold_triggered boolean := false;
begin
  if v_uid is null then
    raise exception 'Unauthorized' using errcode = '28000';
  end if;

  if p_amount_cop <= 0 then
    raise exception 'amount_cop must be greater than 0' using errcode = '22023';
  end if;

  if p_occurred_at > now() then
    raise exception 'occurred_at cannot be in the future' using errcode = '22023';
  end if;

  -- Idempotencia: si ya existe, devolver estado sin re-aplicar saldo
  select * into v_existing
  from public.transactions
  where idempotency_key = p_idempotency_key
    and user_id = v_uid;

  if found then
    select balance_cop into v_new_balance
    from public.accounts
    where id = v_existing.account_id and user_id = v_uid;

    return jsonb_build_object(
      'idempotent_replay', true,
      'transaction_id', v_existing.id,
      'new_balance_cop', v_new_balance,
      'threshold_triggered', false
    );
  end if;

  -- Bloquear cuenta para evitar carreras
  perform 1
  from public.accounts
  where id = p_account_id and user_id = v_uid
  for update;

  if not found then
    raise exception 'Account not found or not owned by user' using errcode = '42501';
  end if;

  insert into public.transactions (
    user_id, idempotency_key, account_id, category_id,
    title, type, amount_cop, occurred_at
  ) values (
    v_uid, p_idempotency_key, p_account_id, p_category_id,
    trim(p_title), p_type, p_amount_cop, p_occurred_at
  )
  returning * into v_inserted;

  v_delta := case when p_type = 'INCOME' then p_amount_cop else -p_amount_cop end;

  update public.accounts
  set balance_cop = balance_cop + v_delta
  where id = p_account_id and user_id = v_uid
  returning balance_cop into v_new_balance;

  -- Evaluar umbral mensual si es gasto
  if p_type = 'EXPENSE' then
    select monthly_limit_cop, warning_percent
      into v_limit, v_warn_pct
    from public.budget_thresholds
    where user_id = v_uid and category_id = p_category_id;

    if found and v_limit > 0 then
      select coalesce(sum(amount_cop), 0)
        into v_spent_month
      from public.transactions
      where user_id = v_uid
        and category_id = p_category_id
        and type = 'EXPENSE'
        and date_trunc('month', occurred_at at time zone 'America/Bogota') =
            date_trunc('month', p_occurred_at at time zone 'America/Bogota');

      v_threshold_triggered := (v_spent_month::numeric * 100.0 / v_limit::numeric) >= v_warn_pct;
    end if;
  end if;

  return jsonb_build_object(
    'idempotent_replay', false,
    'transaction_id', v_inserted.id,
    'new_balance_cop', v_new_balance,
    'threshold_triggered', v_threshold_triggered,
    'spent_month_cop', v_spent_month,
    'limit_cop', coalesce(v_limit, 0)
  );
end;
$$;

-- =========================================================
-- 2. EDITAR TRANSACCIÓN (RECÁLCULO RETROACTIVO)
-- =========================================================
create or replace function public.rpc_edit_transaction(
  p_tx_id uuid,
  p_account_id uuid,
  p_category_id uuid,
  p_title text,
  p_type public.tx_type,
  p_amount_cop bigint,
  p_occurred_at timestamptz
)
returns jsonb
language plpgsql
security invoker
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_old public.transactions%rowtype;
  v_old_delta bigint;
  v_new_delta bigint;
  v_updated public.transactions%rowtype;
begin
  if v_uid is null then
    raise exception 'Unauthorized' using errcode = '28000';
  end if;

  if p_amount_cop <= 0 then
    raise exception 'amount_cop must be greater than 0' using errcode = '22023';
  end if;

  if p_occurred_at > now() then
    raise exception 'occurred_at cannot be in the future' using errcode = '22023';
  end if;

  select * into v_old
  from public.transactions
  where id = p_tx_id and user_id = v_uid
  for update;

  if not found then
    raise exception 'Transaction not found' using errcode = 'P0002';
  end if;

  -- Bloquear cuentas involucradas en orden determinístico para evitar deadlocks
  if v_old.account_id = p_account_id then
    perform 1 from public.accounts where id = p_account_id and user_id = v_uid for update;
  elsif v_old.account_id < p_account_id then
    perform 1 from public.accounts where id = v_old.account_id and user_id = v_uid for update;
    perform 1 from public.accounts where id = p_account_id and user_id = v_uid for update;
  else
    perform 1 from public.accounts where id = p_account_id and user_id = v_uid for update;
    perform 1 from public.accounts where id = v_old.account_id and user_id = v_uid for update;
  end if;

  v_old_delta := case when v_old.type = 'INCOME' then v_old.amount_cop else -v_old.amount_cop end;
  v_new_delta := case when p_type = 'INCOME' then p_amount_cop else -p_amount_cop end;

  if v_old.account_id = p_account_id then
    update public.accounts
    set balance_cop = balance_cop - v_old_delta + v_new_delta
    where id = p_account_id and user_id = v_uid;
  else
    update public.accounts
    set balance_cop = balance_cop - v_old_delta
    where id = v_old.account_id and user_id = v_uid;

    update public.accounts
    set balance_cop = balance_cop + v_new_delta
    where id = p_account_id and user_id = v_uid;
  end if;

  update public.transactions
  set
    account_id = p_account_id,
    category_id = p_category_id,
    title = trim(p_title),
    type = p_type,
    amount_cop = p_amount_cop,
    occurred_at = p_occurred_at
  where id = p_tx_id and user_id = v_uid
  returning * into v_updated;

  return jsonb_build_object(
    'transaction_id', v_updated.id,
    'old_account_id', v_old.account_id,
    'new_account_id', v_updated.account_id,
    'amount_cop', v_updated.amount_cop
  );
end;
$$;

-- =========================================================
-- 3. ELIMINAR TRANSACCIÓN (REVERSA SALDO)
-- =========================================================
create or replace function public.rpc_delete_transaction(
  p_tx_id uuid
)
returns jsonb
language plpgsql
security invoker
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_old public.transactions%rowtype;
  v_old_delta bigint;
  v_new_balance bigint;
begin
  if v_uid is null then
    raise exception 'Unauthorized' using errcode = '28000';
  end if;

  select * into v_old
  from public.transactions
  where id = p_tx_id and user_id = v_uid
  for update;

  if not found then
    raise exception 'Transaction not found' using errcode = 'P0002';
  end if;

  perform 1 from public.accounts where id = v_old.account_id and user_id = v_uid for update;

  v_old_delta := case when v_old.type = 'INCOME' then v_old.amount_cop else -v_old.amount_cop end;

  delete from public.transactions where id = p_tx_id and user_id = v_uid;

  update public.accounts
  set balance_cop = balance_cop - v_old_delta
  where id = v_old.account_id and user_id = v_uid
  returning balance_cop into v_new_balance;

  return jsonb_build_object(
    'deleted_id', p_tx_id,
    'account_id', v_old.account_id,
    'new_balance_cop', v_new_balance
  );
end;
$$;

-- =========================================================
-- 4. TRANSFERENCIA INTERNA (NEUTRA EN FLUJO NETO)
-- =========================================================
create or replace function public.rpc_execute_transfer(
  p_idempotency_key uuid,
  p_from_account_id uuid,
  p_to_account_id uuid,
  p_amount_cop bigint,
  p_note text,
  p_occurred_at timestamptz
)
returns jsonb
language plpgsql
security invoker
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_existing public.transfers%rowtype;
  v_inserted public.transfers%rowtype;
  v_from_bal bigint;
  v_to_bal bigint;
begin
  if v_uid is null then
    raise exception 'Unauthorized' using errcode = '28000';
  end if;

  if p_from_account_id = p_to_account_id then
    raise exception 'from_account_id and to_account_id must differ' using errcode = '22023';
  end if;

  if p_amount_cop <= 0 then
    raise exception 'amount_cop must be greater than 0' using errcode = '22023';
  end if;

  if p_occurred_at > now() then
    raise exception 'occurred_at cannot be in the future' using errcode = '22023';
  end if;

  select * into v_existing
  from public.transfers
  where idempotency_key = p_idempotency_key and user_id = v_uid;

  if found then
    select balance_cop into v_from_bal from public.accounts where id = v_existing.from_account_id and user_id = v_uid;
    select balance_cop into v_to_bal from public.accounts where id = v_existing.to_account_id and user_id = v_uid;

    return jsonb_build_object(
      'idempotent_replay', true,
      'transfer_id', v_existing.id,
      'from_balance_cop', v_from_bal,
      'to_balance_cop', v_to_bal
    );
  end if;

  if p_from_account_id < p_to_account_id then
    perform 1 from public.accounts where id = p_from_account_id and user_id = v_uid for update;
    perform 1 from public.accounts where id = p_to_account_id and user_id = v_uid for update;
  else
    perform 1 from public.accounts where id = p_to_account_id and user_id = v_uid for update;
    perform 1 from public.accounts where id = p_from_account_id and user_id = v_uid for update;
  end if;

  insert into public.transfers (
    user_id, idempotency_key, from_account_id, to_account_id,
    amount_cop, note, occurred_at
  ) values (
    v_uid, p_idempotency_key, p_from_account_id, p_to_account_id,
    p_amount_cop, nullif(trim(coalesce(p_note, '')), ''), p_occurred_at
  )
  returning * into v_inserted;

  update public.accounts
  set balance_cop = balance_cop - p_amount_cop
  where id = p_from_account_id and user_id = v_uid
  returning balance_cop into v_from_bal;

  update public.accounts
  set balance_cop = balance_cop + p_amount_cop
  where id = p_to_account_id and user_id = v_uid
  returning balance_cop into v_to_bal;

  return jsonb_build_object(
    'idempotent_replay', false,
    'transfer_id', v_inserted.id,
    'from_balance_cop', v_from_bal,
    'to_balance_cop', v_to_bal
  );
end;
$$;

-- Permisos estrictos: solo usuarios autenticados
revoke all on function public.rpc_add_transaction(uuid, uuid, uuid, text, public.tx_type, bigint, timestamptz) from public;
revoke all on function public.rpc_edit_transaction(uuid, uuid, uuid, text, public.tx_type, bigint, timestamptz) from public;
revoke all on function public.rpc_delete_transaction(uuid) from public;
revoke all on function public.rpc_execute_transfer(uuid, uuid, uuid, bigint, text, timestamptz) from public;

grant execute on function public.rpc_add_transaction(uuid, uuid, uuid, text, public.tx_type, bigint, timestamptz) to authenticated;
grant execute on function public.rpc_edit_transaction(uuid, uuid, uuid, text, public.tx_type, bigint, timestamptz) to authenticated;
grant execute on function public.rpc_delete_transaction(uuid) to authenticated;
grant execute on function public.rpc_execute_transfer(uuid, uuid, uuid, bigint, text, timestamptz) to authenticated;