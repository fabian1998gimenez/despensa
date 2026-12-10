-- Migración 07: cargar deuda manual a un cliente (solo administrador) y anularla si hubo un error
create or replace function public.registrar_deuda(cid uuid, monto bigint, concepto text, compromiso date) returns bigint
language plpgsql security definer set search_path = public as
$$ declare nid bigint; begin
  perform _req_admin();
  if not exists (select 1 from clientes where id = cid) then raise exception 'Cliente no encontrado'; end if;
  if monto is null or monto <= 0 then raise exception 'Ingresá un monto mayor a cero'; end if;
  insert into cuenta(cliente_id, tipo, monto, referencia, compromiso, usuario, usuario_nombre)
  values (cid, 'cargo', monto, coalesce(nullif(trim(concepto),''),'Deuda cargada a mano'), registrar_deuda.compromiso, auth.uid(), mi_nombre())
  returning id into nid;
  if registrar_deuda.compromiso is not null then update clientes set compromiso = registrar_deuda.compromiso where id = cid; end if;
  return saldo_cliente(cid);
end $$;

create or replace function public.anular_deuda(lid bigint) returns bigint
language plpgsql security definer set search_path = public as
$$ declare l cuenta; begin
  perform _req_admin();
  select * into l from cuenta where id = lid for update;
  if not found or l.tipo <> 'cargo' or l.venta_id is not null then raise exception 'Solo se pueden anular deudas cargadas a mano'; end if;
  if exists (select 1 from cuenta where tipo = 'anul' and venta_id is null and referencia = 'Anulación de deuda #' || lid) then raise exception 'Esa deuda ya fue anulada'; end if;
  insert into cuenta(cliente_id, tipo, monto, referencia, usuario, usuario_nombre)
  values (l.cliente_id, 'anul', l.monto, 'Anulación de deuda #' || lid, auth.uid(), mi_nombre());
  return saldo_cliente(l.cliente_id);
end $$;

revoke all on function public.registrar_deuda(uuid,bigint,text,date) from public, anon;
revoke all on function public.anular_deuda(bigint) from public, anon;
grant execute on function public.registrar_deuda(uuid,bigint,text,date) to authenticated;
grant execute on function public.anular_deuda(bigint) to authenticated;
