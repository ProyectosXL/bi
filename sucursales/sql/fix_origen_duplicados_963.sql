-- ═══════════════════════════════════════════════════════════════════════
-- MDP FLORIDA (963) — arreglo EN EL ORIGEN de las ventas duplicadas.
-- Correr en: XL-LAKERBIS / FRANQUICIAS_LAKERS.
--
-- CAUSA (confirmada 24/11/2026, diag_origen_duplicados_963.sql D.1–D.3):
--  · El local cambió de código: 925 (viejo) → 963 (nuevo). En el maestro
--    RO_SUCURSALES_LAKERS_CON_REEMPLAZOS, 925 tiene NRO_SUC_ACTUAL = 963.
--  · Del 01/11 al 11/11 los 92 comprobantes B0001900026777 … 26868 (y
--    A0001900000206) entraron en Tango con LOS DOS códigos: 925 y 963.
--    Desde el 12/11 solo llegan como 963.
--  · La vista BI_SALES_SUCURSALES pasa 925 → 963, así que cada comprobante
--    aparece dos veces. Como el job "BI - FRANQUICIAS" borra y recarga los
--    últimos 30 días todas las noches, cualquier limpieza en XL-APPS se pierde.
--  · 748 (hija de 963, talonario B00021) es otra caja del local: es legítimo
--    que sume a 963. No se toca.
--
-- ARREGLO: marcar como anuladas (ESTADO = 'ANU') las 93 cabeceras que
-- quedaron bajo 925 y también existen bajo 963, y reprocesar 963 del 01 al
-- 11/11. No se borra nada: las claves foráneas de Tango impiden el DELETE y
-- el UPDATE se puede revertir desde la tabla de respaldo.
--
-- ANTES DE CORRER: estas tablas se alimentan de la replicación de Tango de
-- franquicias. Confirmar con quien la administra que 925 ya no se replica
-- (si se vuelve a sincronizar, las copias regresan).
-- ═══════════════════════════════════════════════════════════════════════

USE [FRANQUICIAS_LAKERS];

DECLARE @viejo INT  = 925;
DECLARE @nuevo INT  = 963;
DECLARE @desde DATE = '2026-11-01';
DECLARE @hasta DATE = '2026-11-12';   -- exclusivo

-- Comprobantes que están bajo los dos códigos
IF OBJECT_ID('tempdb..#dup') IS NOT NULL DROP TABLE #dup;
SELECT v.T_COMP, v.N_COMP
INTO #dup
FROM dbo.CTA02 v
WHERE v.NRO_SUCURS = @viejo
  AND v.FECHA_EMIS >= @desde AND v.FECHA_EMIS < @hasta
  AND EXISTS (SELECT 1 FROM dbo.CTA02 n
              WHERE n.NRO_SUCURS = @nuevo
                AND n.T_COMP = v.T_COMP AND n.N_COMP = v.N_COMP);

-- ── 0) Vista previa (no modifica nada) ────────────────────────────────
SELECT 'comprobantes duplicados' AS que, COUNT(*) AS cantidad FROM #dup;   -- esperado: 93
-- Vista previa 24/11: 93 comprobantes; CTA02 93, CTA03 146 (= las 146 filas
-- sobrantes en XL-APPS), CTA34 54. Renglones idénticos en las dos copias.
-- Cobranzas de los 9 tickets con medio de pago distinto: solo existen bajo
-- 963 (tarjeta, en cuotas); bajo 925 no hay → la versión buena es la de 963.

SELECT 'CTA02 a borrar' AS tabla, COUNT(*) AS filas
FROM dbo.CTA02 a JOIN #dup d ON d.T_COMP = a.T_COMP AND d.N_COMP = a.N_COMP
WHERE a.NRO_SUCURS = @viejo
UNION ALL
SELECT 'CTA03 a borrar', COUNT(*)
FROM dbo.CTA03 b JOIN #dup d ON d.T_COMP = b.T_COMP AND d.N_COMP = b.N_COMP
WHERE b.NRO_SUCURS = @viejo
UNION ALL
SELECT 'CTA34 a borrar', COUNT(*)
FROM dbo.CTA34 c JOIN #dup d ON d.T_COMP = c.T_COMP_REC AND d.N_COMP = c.N_COMP_REC
WHERE c.NRO_SUCURS = @viejo;

-- Renglones: las dos copias tienen que coincidir. Si algún comprobante da
-- distinto, NO seguir y revisarlo.
SELECT d.N_COMP,
       SUM(CASE WHEN b.NRO_SUCURS = @viejo THEN 1 ELSE 0 END) AS renglones_925,
       SUM(CASE WHEN b.NRO_SUCURS = @nuevo THEN 1 ELSE 0 END) AS renglones_963,
       SUM(CASE WHEN b.NRO_SUCURS = @viejo THEN b.IMP_NETO_P ELSE 0 END) AS neto_925,
       SUM(CASE WHEN b.NRO_SUCURS = @nuevo THEN b.IMP_NETO_P ELSE 0 END) AS neto_963
FROM #dup d
JOIN dbo.CTA03 b ON b.T_COMP = d.T_COMP AND b.N_COMP = d.N_COMP
               AND b.NRO_SUCURS IN (@viejo, @nuevo)
GROUP BY d.N_COMP
HAVING SUM(CASE WHEN b.NRO_SUCURS = @viejo THEN 1 ELSE 0 END)
    <> SUM(CASE WHEN b.NRO_SUCURS = @nuevo THEN 1 ELSE 0 END)
    OR SUM(CASE WHEN b.NRO_SUCURS = @viejo THEN b.IMP_NETO_P ELSE 0 END)
    <> SUM(CASE WHEN b.NRO_SUCURS = @nuevo THEN b.IMP_NETO_P ELSE 0 END);
-- Esperado: vacío.

-- Cobranzas (cuotas / medio de pago) de los 9 tickets donde las copias
-- difieren: para saber cuál de las dos versiones es la correcta.
SELECT c.NRO_SUCURS, c.N_COMP_REC, c.FECHA_REC, c.IMPORTE_TO, c.CANT_CUOTA
FROM dbo.CTA34 c
WHERE c.NRO_SUCURS IN (@viejo, @nuevo)
  AND c.N_COMP_REC BETWEEN 'B0001900026858' AND 'B0001900026866'
ORDER BY c.N_COMP_REC, c.NRO_SUCURS;
-- Si la versión buena es la de 925, avisar antes de borrar.

-- ── 0.b) ¿Qué vistas leen CTA02 y cuáles filtran anulados? ────────────
-- Intento del 24/11: el DELETE falla por claves foráneas
-- (CTA_RENGLON_FACTURA_PROMOCION → CTA03, CTA04 → CTA02). Borrar un
-- comprobante de Tango arrastra varias tablas hijas, así que en vez de
-- borrar se marcan las 93 copias de 925 como ANULADAS (ESTADO = 'ANU'):
-- la vista de ventas ya excluye ESTADO = 'ANU'. Esta query muestra si las
-- demás vistas también lo hacen ("filtra_anu" = 1).
SELECT o.name AS vista,
       CASE WHEN m.definition LIKE '%ANU%' THEN 1 ELSE 0 END AS filtra_anu
FROM sys.sql_modules m
JOIN sys.objects o ON o.object_id = m.object_id
WHERE o.type = 'V' AND m.definition LIKE '%CTA02%'
  AND o.name LIKE 'BI[_]%'
ORDER BY o.name;
-- Importan BI_SALES_SUCURSALES, BI_SALES_TICKETS, BI_SALES_TOTAL_TICKETS y
-- la de PORC_INCREMENTAL. Si alguna da 0, avisar antes de seguir.

-- ── 1) Marcar como anuladas las copias bajo 925 ───────────────────────
SET XACT_ABORT ON;   -- ante cualquier error se deshace todo
BEGIN TRAN;

-- Respaldo del estado original (para poder revertir)
IF OBJECT_ID('dbo.BK_CTA02_ESTADO_925_963') IS NULL
    SELECT a.NRO_SUCURS, a.T_COMP, a.N_COMP, a.ESTADO, GETDATE() AS fecha_bk
    INTO dbo.BK_CTA02_ESTADO_925_963
    FROM dbo.CTA02 a
    JOIN #dup d ON d.T_COMP = a.T_COMP AND d.N_COMP = a.N_COMP
    WHERE a.NRO_SUCURS = @viejo;

UPDATE a SET a.ESTADO = 'ANU'
FROM dbo.CTA02 a
JOIN #dup d ON d.T_COMP = a.T_COMP AND d.N_COMP = a.N_COMP
WHERE a.NRO_SUCURS = @viejo;
PRINT CONCAT('CTA02 marcadas ANU: ', @@ROWCOUNT);   -- esperado: 93

-- Para revertir (no correr salvo que haga falta):
-- UPDATE a SET a.ESTADO = b.ESTADO
-- FROM dbo.CTA02 a
-- JOIN dbo.BK_CTA02_ESTADO_925_963 b
--   ON b.NRO_SUCURS = a.NRO_SUCURS AND b.T_COMP = a.T_COMP AND b.N_COMP = a.N_COMP;

-- Control en la vista: del 01 al 11/11, renglones = distintos.
SELECT CAST(FECHA AS DATE) AS dia, COUNT(*) AS renglones,
       COUNT(DISTINCT CONCAT(N_COMP, '|', COD_ARTICU, '|', IMPORTE, '|', CANTIDAD)) AS distintos,
       SUM(IMPORTE) AS importe
FROM dbo.BI_SALES_SUCURSALES
WHERE NRO_SUCURS = @nuevo AND FECHA >= @desde AND FECHA < @hasta
GROUP BY CAST(FECHA AS DATE)
ORDER BY dia;
-- Total esperado 01–11/11: 8.690.270 (suma del "real" día por día, A.1).
-- Lo importante: renglones = distintos en todos los días.

ROLLBACK;   -- ← cambiar a COMMIT solo si todo lo de arriba da bien

-- ── 2) Después del COMMIT: recargar 963 en XL-APPS sin esperar a la noche ─
-- EXEC dbo.SJ_SP_BI_REPROCESO_GENERAL_FRANQUICIAS
--      @NRO_SUCURS = 963, @FECHA_DESDE = '2026-11-01', @FECHA_HASTA = '2026-11-11';
