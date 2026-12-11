-- Saldá · Los meses pasados no cambian al editar cuotas o pagos.
-- Antes, agregar una cuota o marcar "+1 cobrada" reescribía las cuotas fuera de saldo del último
-- snapshot aunque fuera de un mes anterior, e inflaba ese total. Ahora solo cambia el mes en curso,
-- que toma las cuotas directamente de debt_installments (igual que v_debt_status).

-- 1. Las cuotas solo actualizan snapshots del mes en curso (o futuros) -----------------
create or replace function public.installments_sync_snapshot()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_debt uuid := coalesce(new.debt_id, old.debt_id);
begin
  update public.monthly_snapshots s
     set cuotas_fuera_saldo = public.debt_fuera_saldo(v_debt)
   where s.debt_id = v_debt
     and s.periodo >= public.current_period();
  return null;
end;
$$;

-- 2. Editar un pago de un mes pasado actualiza el saldo, pero conserva sus cuotas fuera de saldo
create or replace function public.refresh_snapshot(p_debt_id uuid, p_periodo date)
returns void
language plpgsql
set search_path = ''
as $$
declare
  v_saldo numeric(12,2);
  v_user uuid;
begin
  select p.saldo_despues, p.user_id
    into v_saldo, v_user
  from public.payments p
  where p.debt_id = p_debt_id and p.periodo = p_periodo
  order by p.fecha desc, p.created_at desc
  limit 1;

  if found then
    insert into public.monthly_snapshots as ms (user_id, debt_id, periodo, saldo, cuotas_fuera_saldo, origen)
    values (v_user, p_debt_id, p_periodo, v_saldo, public.debt_fuera_saldo(p_debt_id), 'registro')
    on conflict (debt_id, periodo) do update
      set saldo = excluded.saldo,
          cuotas_fuera_saldo = case
            when excluded.periodo >= public.current_period() then excluded.cuotas_fuera_saldo
            else ms.cuotas_fuera_saldo
          end,
          origen = 'registro';
  else
    delete from public.monthly_snapshots s
    where s.debt_id = p_debt_id and s.periodo = p_periodo and s.origen = 'registro';
  end if;
end;
$$;

-- 3. El mes en curso muestra las cuotas vigentes aunque todavía no tenga un snapshot propio
create or replace view public.v_monthly_balances with (security_invoker = true) as
select
  p.user_id,
  p.periodo,
  d.id as debt_id,
  d.nombre,
  coalesce(fb.saldo, s.saldo)::numeric(12,2) as saldo,
  c.cuotas_fuera_saldo,
  (coalesce(fb.saldo, s.saldo) + c.cuotas_fuera_saldo)::numeric(12,2) as total_real,
  s.origen,
  (s.periodo = p.periodo) as es_registrado
from public.v_user_periods p
join public.debts d
  on d.user_id = p.user_id
 and (d.cerrada_en is null or p.periodo <= d.cerrada_en)
join lateral (
  select ms.periodo, ms.saldo, ms.cuotas_fuera_saldo, ms.origen
  from public.monthly_snapshots ms
  where ms.debt_id = d.id and ms.periodo <= p.periodo
  order by ms.periodo desc
  limit 1
) s on true
cross join lateral (
  select (case
    when p.periodo >= public.current_period() then public.debt_fuera_saldo(d.id)
    else s.cuotas_fuera_saldo
  end)::numeric(12,2) as cuotas_fuera_saldo
) c
left join lateral (
  -- Interés fijo: el saldo crece cada mes aunque no haya pagos (salvo el mes en que se paga
  -- o se corrige a mano).
  select public.flat_balance_at(d.id, p.periodo) as saldo
  where d.interes_modo = 'monto_original'
    and p.periodo >= date_trunc('month', d.fecha_base)::date
    and not (s.periodo = p.periodo and s.origen in ('registro', 'manual'))
) fb on true;
