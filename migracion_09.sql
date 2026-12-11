-- Migración 09 · Corrige "UPDATE requires a WHERE clause" al registrar envases devueltos
-- (Supabase no permite UPDATE sin WHERE; la fila de configuración es siempre id = 1).
create or replace function public._env(tipo text, cant int, ref text) returns void
language plpgsql security definer set search_path = public as
$$ declare saldo int; begin
  if cant = 0 then return; end if;
  if tipo = 'chica' then update config set envases_chica = envases_chica + cant where id = 1 returning envases_chica into saldo;
  else update config set envases_grande = envases_grande + cant where id = 1 returning envases_grande into saldo; end if;
  insert into movimientos(sku, nombre, tipo, cantidad, stock_resultante, referencia, usuario, usuario_nombre)
  values (case when tipo='chica' then 'ENV-CH' else 'ENV-GR' end,
          case when tipo='chica' then 'Envases vacíos chicos' else 'Envases vacíos grandes' end,
          'envase', cant, saldo, ref, auth.uid(), mi_nombre());
end $$;
