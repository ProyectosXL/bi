USE [POWER_BI_CONTROL];
GO
-- ============================================================
-- diag_despacho_corte.sql
-- Verificación del corte de las 12 hs en RO_SP_DESPACHO (30/11/2026).
-- Correr bloque por bloque. Período: @DESDE / @HASTA (por defecto nov-2026).
-- Reproduce la regla del SP sin pasar por él, para comparar.
-- ============================================================

-- ── Bloque 0: cronograma copiado de Tango. Esperado: ~100 clientes;
-- ── Unicenter (GTNUNI) con martes (3) y viernes (6).
SELECT COUNT(DISTINCT COD_CLIENT) AS CLIENTES, COUNT(*) AS DIAS_SALIDA, MAX(FECHA_SYNC) AS ULTIMO_SYNC
FROM dbo.RO_T_CRONO_DESPACHO;
SELECT * FROM dbo.RO_T_CRONO_DESPACHO WHERE COD_CLIENT IN ('GTNUNI', 'GTCABA', 'FRUSH');
GO

-- ── Bloque 1: estado de la tabla de horas de ingreso ─────────────────
-- Esperado: FILAS > 0, ULTIMO_INGRESO = hoy o ayer, SIN_HORA cerca de 0.
SELECT COUNT(*)                                                   AS FILAS,
       MIN(FECHA_INGRESO)                                         AS PRIMER_INGRESO,
       MAX(FECHA_INGRESO)                                         AS ULTIMO_INGRESO,
       SUM(CASE WHEN FECHA_HORA_INGRESO IS NULL THEN 1 ELSE 0 END) AS SIN_HORA,
       SUM(CASE WHEN CAST(FECHA_HORA_INGRESO AS TIME) >= '12:00' THEN 1 ELSE 0 END) AS DESPUES_12,
       MAX(FECHA_SYNC)                                            AS ULTIMO_SYNC
FROM dbo.RO_T_PEDIDO_INGRESO;
GO

-- ── Base #V: correr este bloque primero; los siguientes se pueden ──────
-- ── correr sueltos mientras la sesión siga abierta. ────────────────────
-- Misma lógica que RO_SP_DESPACHO (#CAL, #CRONO, corte, PROX_AJ).
-- Borrado en un batch aparte: si quedaron temporales de una corrida
-- anterior con otras columnas, SQL Server compila el batch contra esas
-- y falla ("Invalid column name") antes de llegar al DROP.
IF OBJECT_ID('tempdb..#P')     IS NOT NULL DROP TABLE #P;
IF OBJECT_ID('tempdb..#CAL')   IS NOT NULL DROP TABLE #CAL;
IF OBJECT_ID('tempdb..#CRONO') IS NOT NULL DROP TABLE #CRONO;
IF OBJECT_ID('tempdb..#V')     IS NOT NULL DROP TABLE #V;
GO

IF OBJECT_ID('tempdb..#P') IS NOT NULL DROP TABLE #P;
SELECT CAST('2026-11-01' AS DATE) AS DESDE, CAST('2026-11-30' AS DATE) AS HASTA INTO #P;

DECLARE @DESDE DATE, @HASTA DATE, @HOY DATE = CAST(GETDATE() AS DATE);
SELECT @DESDE = DESDE, @HASTA = HASTA FROM #P;
DECLARE @HASTA_EXCL DATE = DATEADD(DAY, 1, @HASTA);

-- Días hábiles: calendario general (un feriado nunca cuenta)
IF OBJECT_ID('tempdb..#CAL') IS NOT NULL DROP TABLE #CAL;
SELECT k.FECHA, k.DIA_SEMANA, k.DIA_LABORAL, k.DIA_LABORAL AS LAB
INTO #CAL
FROM dbo.RO_T_CALENDARIO k
WHERE k.FECHA BETWEEN DATEADD(DAY, -60, @DESDE) AND DATEADD(DAY, 60, @HOY);
CREATE UNIQUE CLUSTERED INDEX IX_CAL ON #CAL (FECHA);

-- Días de salida: cronograma de Tango + deducidos del historial
IF OBJECT_ID('tempdb..#CRONO') IS NOT NULL DROP TABLE #CRONO;
SELECT COD_CLIENT, DIA_SEMANA, CAST('TANGO' AS VARCHAR(10)) AS FUENTE
INTO #CRONO
FROM dbo.RO_T_CRONO_DESPACHO;

INSERT INTO #CRONO (COD_CLIENT, DIA_SEMANA, FUENTE)
SELECT p.COD_CLIENT, k.DIA_SEMANA, 'HISTORIAL'
FROM dbo.RO_T_DESPACHO_PEDIDOS d
JOIN dbo.RO_T_PEDIDO_INGRESO p
  ON p.NRO_PEDIDO = LTRIM(RTRIM(d.NRO_PEDIDO)) COLLATE DATABASE_DEFAULT
 AND p.TALON_PED  = d.TALON_PED
JOIN dbo.RO_T_CALENDARIO k ON k.FECHA = CAST(d.PROX_DESPACHO AS DATE)
WHERE d.PROX_DESPACHO >= DATEADD(DAY, -90, @HOY) AND d.PROX_DESPACHO < @HOY
  AND p.COD_CLIENT IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM dbo.RO_T_CRONO_DESPACHO c WHERE c.COD_CLIENT = p.COD_CLIENT)
GROUP BY p.COD_CLIENT, k.DIA_SEMANA
HAVING COUNT(DISTINCT DATEDIFF(WEEK, '19000101', d.PROX_DESPACHO)) >= 3;

IF OBJECT_ID('tempdb..#V') IS NOT NULL DROP TABLE #V;
SELECT d.CLIENTE, p.COD_CLIENT, d.CANAL, d.NRO_PEDIDO, d.TALON_PED, d.N_COMP,
       d.PROX_DESPACHO, d.FECHA_GUIA, d.ESTADO_DESPACHO,
       p.FECHA_HORA_INGRESO,
       ie.ING_EF,
       h.HAB AS DIAS_HABILES,
       fb.FERIADO,
       fb.PROX_BASE,
       c.CORTE,
       CASE WHEN nx.FECHA IS NOT NULL THEN nx.FUENTE
            WHEN c.CORTE = 1          THEN '+7 DIAS' END AS ORIGEN_AJ,
       a.PROX_AJ,
       -- Calculado acá (no con ALTER + UPDATE) para heredar la collation de
       -- ESTADO_DESPACHO, igual que en el SP.
       CASE WHEN (c.CORTE = 1 OR fb.FERIADO = 1) AND d.ESTADO_DESPACHO = 'FUERA DE PLAZO'
                 AND DATEDIFF(DAY, d.FECHA_GUIA, a.PROX_AJ) >= 0 THEN 'EN TERMINO'
            ELSE d.ESTADO_DESPACHO END AS ESTADO_AJ
INTO #V
FROM dbo.RO_T_DESPACHO_PEDIDOS d
LEFT JOIN dbo.RO_T_PEDIDO_INGRESO p
       ON p.NRO_PEDIDO = LTRIM(RTRIM(d.NRO_PEDIDO)) COLLATE DATABASE_DEFAULT
      AND p.TALON_PED  = d.TALON_PED
OUTER APPLY (
    SELECT CASE WHEN cal.LAB = 0 THEN sig.FECHA ELSE p.FECHA_HORA_INGRESO END AS ING_EF
    FROM #CAL cal
    OUTER APPLY (SELECT TOP 1 CAST(k.FECHA AS DATETIME) AS FECHA FROM #CAL k
                 WHERE k.FECHA > cal.FECHA AND k.LAB = 1 ORDER BY k.FECHA) sig
    WHERE cal.FECHA = CAST(p.FECHA_HORA_INGRESO AS DATE)
) ef
CROSS APPLY (SELECT ISNULL(ef.ING_EF, p.FECHA_HORA_INGRESO) AS ING_EF) ie
-- Paso 1: fecha comprometida en día no hábil -> siguiente salida del cliente
OUTER APPLY (SELECT k.LAB FROM #CAL k WHERE k.FECHA = CAST(d.PROX_DESPACHO AS DATE)) pc
OUTER APPLY (SELECT TOP 1 CAST(k.FECHA AS DATETIME) AS FECHA
             FROM #CAL k JOIN #CRONO cr ON cr.DIA_SEMANA = k.DIA_SEMANA
             WHERE pc.LAB = 0 AND cr.COD_CLIENT = p.COD_CLIENT
               AND k.FECHA >  CAST(d.PROX_DESPACHO AS DATE)
               AND k.FECHA <= DATEADD(DAY, 14, CAST(d.PROX_DESPACHO AS DATE))
               AND k.LAB = 1
             ORDER BY k.FECHA) nf
OUTER APPLY (SELECT TOP 1 CAST(k.FECHA AS DATETIME) AS FECHA FROM #CAL k
             WHERE pc.LAB = 0 AND k.FECHA > CAST(d.PROX_DESPACHO AS DATE) AND k.LAB = 1
             ORDER BY k.FECHA) nh
CROSS APPLY (SELECT CASE WHEN pc.LAB = 0 THEN 1 ELSE 0 END AS FERIADO,
                    CASE WHEN pc.LAB = 0 THEN COALESCE(nf.FECHA, nh.FECHA, d.PROX_DESPACHO)
                         ELSE d.PROX_DESPACHO END AS PROX_BASE) fb
-- Paso 2: corte de las 12 hs sobre PROX_BASE
OUTER APPLY (SELECT COUNT(*) AS HAB FROM #CAL k
             WHERE k.FECHA > CAST(ie.ING_EF AS DATE) AND k.FECHA <= CAST(fb.PROX_BASE AS DATE)
               AND k.LAB = 1) h
CROSS APPLY (SELECT CASE WHEN CAST(ie.ING_EF AS TIME) >= '12:00'
                          AND CAST(fb.PROX_BASE AS DATE) >= CAST(ie.ING_EF AS DATE)
                          AND h.HAB <= 2
                         THEN 1 ELSE 0 END AS CORTE) c
OUTER APPLY (SELECT TOP 1 CAST(k.FECHA AS DATETIME) AS FECHA, cr.FUENTE
             FROM #CAL k
             JOIN #CRONO cr ON cr.DIA_SEMANA = k.DIA_SEMANA
             WHERE c.CORTE = 1 AND cr.COD_CLIENT = p.COD_CLIENT
               AND k.FECHA >  CAST(fb.PROX_BASE AS DATE)
               AND k.FECHA <= DATEADD(DAY, 14, CAST(fb.PROX_BASE AS DATE))
               AND k.LAB = 1
             ORDER BY k.FECHA) nx
CROSS APPLY (SELECT CASE WHEN c.CORTE = 1 THEN ISNULL(nx.FECHA, DATEADD(DAY, 7, fb.PROX_BASE))
                         ELSE fb.PROX_BASE END AS PROX_AJ) a
WHERE d.ESTADO_DESPACHO IN ('EN TERMINO','FUERA DE PLAZO')
  AND d.FECHA_GUIA >= @DESDE AND d.FECHA_GUIA < @HASTA_EXCL
  -- igual que el SP: fuera los locales que todavía no abrieron
  AND NOT EXISTS (SELECT 1 FROM dbo.RO_T_SUCURSAL_CLIENTE s
                  WHERE s.COD_CLIENT = p.COD_CLIENT AND s.HABILITADO_CONT = 0);

GO

-- Bloque 2: cruce con Tango. Esperado: PCT_CON_HORA cerca de 100%.
-- Si da bajo, el NRO_PEDIDO/TALON_PED no cruza (formato distinto).
SELECT COUNT(*)                                               AS FILAS,
       SUM(CASE WHEN FECHA_HORA_INGRESO IS NOT NULL THEN 1 ELSE 0 END) AS CON_HORA,
       CAST(100.0 * SUM(CASE WHEN FECHA_HORA_INGRESO IS NOT NULL THEN 1 ELSE 0 END)
            / NULLIF(COUNT(*), 0) AS DECIMAL(5,1))            AS PCT_CON_HORA,
       SUM(CORTE)                                             AS FILAS_CON_CORTE
FROM #V;

-- Bloque 2b: los que NO cruzan. ¿Se concentran en un canal o talonario?
SELECT CANAL, TALON_PED,
       COUNT(*)                       AS FILAS_SIN_HORA,
       MIN(LTRIM(RTRIM(NRO_PEDIDO)))  AS EJ_PEDIDO_MIN,
       MAX(LTRIM(RTRIM(NRO_PEDIDO)))  AS EJ_PEDIDO_MAX,
       MAX(LEN(LTRIM(RTRIM(NRO_PEDIDO)))) AS LARGO
FROM #V
WHERE FECHA_HORA_INGRESO IS NULL
GROUP BY CANAL, TALON_PED
ORDER BY FILAS_SIN_HORA DESC;

-- Bloque 2c: ¿el número existe en Tango con otro talonario?
SELECT TOP 20 v.CANAL, v.TALON_PED AS TALON_DESPACHO, p.TALON_PED AS TALON_TANGO,
       LTRIM(RTRIM(v.NRO_PEDIDO)) AS NRO_PEDIDO, p.FECHA_HORA_INGRESO
FROM #V v
JOIN dbo.RO_T_PEDIDO_INGRESO p
  ON p.NRO_PEDIDO = LTRIM(RTRIM(v.NRO_PEDIDO)) COLLATE DATABASE_DEFAULT
WHERE v.FECHA_HORA_INGRESO IS NULL;

-- Bloque 3: antes / después a nivel comprobante (mismo criterio que el SP).
-- Esperado: DESPACHADOS igual en las dos filas; FUERA_PLAZO igual o menor
-- en DESPUES. La fila DESPUES tiene que coincidir con los KPIs del SP:
--   EXEC dbo.RO_SP_DESPACHO '2026-11-01', '2026-11-30';
SELECT 'ANTES' AS MEDICION,
       COUNT(*) AS DESPACHADOS,
       SUM(F)   AS FUERA_PLAZO,
       CAST(1.0 - 1.0 * SUM(F) / NULLIF(COUNT(*), 0) AS DECIMAL(10,4)) AS EFICACIA
FROM (SELECT N_COMP, MAX(CASE WHEN ESTADO_DESPACHO = 'FUERA DE PLAZO' THEN 1 ELSE 0 END) AS F
      FROM #V GROUP BY N_COMP) x
UNION ALL
SELECT 'DESPUES',
       COUNT(*), SUM(F),
       CAST(1.0 - 1.0 * SUM(F) / NULLIF(COUNT(*), 0) AS DECIMAL(10,4))
FROM (SELECT N_COMP, MAX(CASE WHEN ESTADO_AJ = 'FUERA DE PLAZO' THEN 1 ELSE 0 END) AS F
      FROM #V GROUP BY N_COMP) x;

-- Bloque 4: controles que tienen que dar 0.
SELECT
    -- corridos que entraron antes de las 12 (ingreso efectivo)
    (SELECT COUNT(*) FROM #V WHERE CORTE = 1 AND CAST(ING_EF AS TIME) < '12:00') AS CORTE_ANTES_12,
    -- corridos que entraron en día no hábil
    (SELECT COUNT(*) FROM #V v JOIN #CAL k ON k.FECHA = CAST(v.FECHA_HORA_INGRESO AS DATE)
      WHERE v.CORTE = 1 AND k.LAB = 0) AS CORTE_NO_HABIL,
    -- estado que empeoró
    (SELECT COUNT(*) FROM #V WHERE ESTADO_DESPACHO = 'EN TERMINO' AND ESTADO_AJ = 'FUERA DE PLAZO') AS EMPEORADOS,
    -- cambiados sin corte
    (SELECT COUNT(*) FROM #V WHERE CORTE = 0 AND FERIADO = 0 AND ESTADO_AJ <> ESTADO_DESPACHO) AS CAMBIOS_SIN_AJUSTE,
    -- feriado: la fecha base no puede caer en día no hábil
    (SELECT COUNT(*) FROM #V v JOIN #CAL k ON k.FECHA = CAST(v.PROX_BASE AS DATE)
      WHERE v.FERIADO = 1 AND k.LAB = 0) AS BASE_EN_FERIADO;

-- Bloque 5: pedidos que pasan de FUERA DE PLAZO a EN TERMINO, para revisar
-- a mano contra el cronograma del cliente (ej. martes 16 hs -> jueves).
SELECT TOP 50
    CLIENTE, LTRIM(RTRIM(NRO_PEDIDO)) AS NRO_PEDIDO, N_COMP,
    FECHA_HORA_INGRESO,
    DATENAME(WEEKDAY, FECHA_HORA_INGRESO)  AS DIA_INGRESO,
    DIAS_HABILES,
    CAST(PROX_DESPACHO AS DATE)            AS PROX_CRONOGRAMA,
    DATENAME(WEEKDAY, PROX_DESPACHO)       AS DIA_CRONOGRAMA,
    FERIADO,
    CORTE,
    CAST(PROX_AJ AS DATE)                  AS PROX_AJUSTADO,
    DATENAME(WEEKDAY, PROX_AJ)             AS DIA_AJUSTADO,
    ORIGEN_AJ,
    CAST(FECHA_GUIA AS DATE)               AS FECHA_GUIA,
    ESTADO_DESPACHO                        AS ESTADO_ANTES,
    ESTADO_AJ                              AS ESTADO_DESPUES
FROM #V
WHERE ESTADO_DESPACHO = 'FUERA DE PLAZO' AND ESTADO_AJ = 'EN TERMINO'
ORDER BY FECHA_HORA_INGRESO;

-- Bloque 6: corridos por origen de la fecha ajustada.
-- TANGO = cronograma de Tango; HISTORIAL = días deducidos de PROX_DESPACHO
-- (código no está en el cronograma); +7 DIAS = sin cronograma ni historial.
SELECT CANAL, ORIGEN_AJ, COUNT(DISTINCT N_COMP) AS COMP_CORRIDOS,
       COUNT(DISTINCT CLIENTE) AS CLIENTES
FROM #V
WHERE CORTE = 1
GROUP BY CANAL, ORIGEN_AJ
ORDER BY CANAL, ORIGEN_AJ;

-- Bloque 6b: locales/franquicias corridos que NO salen de Tango (detalle,
-- para pedir que se actualice el cronograma).
SELECT CANAL, CLIENTE, COD_CLIENT, ORIGEN_AJ, COUNT(DISTINCT N_COMP) AS COMP,
       -- 1=Dom 2=Lun 3=Mar 4=Mié 5=Jue 6=Vie 7=Sáb (FOR XML: sin STRING_AGG)
       STUFF((SELECT ',' + CAST(x.DIA_SEMANA AS VARCHAR(1)) FROM #CRONO x
              WHERE x.COD_CLIENT = v.COD_CLIENT ORDER BY x.DIA_SEMANA FOR XML PATH('')), 1, 1, '') AS DIAS_SALIDA
FROM #V v
WHERE CORTE = 1 AND ORIGEN_AJ <> 'TANGO' AND CANAL <> 'MAYORISTAS'
GROUP BY CANAL, CLIENTE, COD_CLIENT, ORIGEN_AJ
ORDER BY COMP DESC;

-- Bloque 7: efecto de los feriados. Comprobantes con fecha comprometida
-- en día no hábil, por fecha, y cuántos pasan a EN TERMINO.
SELECT CAST(PROX_DESPACHO AS DATE) AS PROX_CRONOGRAMA,
       COUNT(DISTINCT N_COMP) AS COMP,
       COUNT(DISTINCT CASE WHEN ESTADO_DESPACHO = 'FUERA DE PLAZO' AND ESTADO_AJ = 'EN TERMINO'
                           THEN N_COMP END) AS PASAN_A_EN_TERMINO
FROM #V
WHERE FERIADO = 1
GROUP BY CAST(PROX_DESPACHO AS DATE)
ORDER BY PROX_CRONOGRAMA;
GO

-- Bloque 8: local de las franquicias. Esperado: SIN_LOCAL cerca de 0.
-- Los que aparecen abajo no tienen su COD_CLIENT en SUCURSALES_LAKERS.
SELECT COUNT(*) AS SUCURSALES, MAX(FECHA_SYNC) AS ULTIMO_SYNC FROM dbo.RO_T_SUCURSAL_CLIENTE;

SELECT v.CANAL,
       COUNT(DISTINCT v.N_COMP) AS COMP,
       COUNT(DISTINCT CASE WHEN s.COD_CLIENT IS NULL THEN v.N_COMP END) AS SIN_LOCAL
FROM #V v
LEFT JOIN dbo.RO_T_SUCURSAL_CLIENTE s ON s.COD_CLIENT = v.COD_CLIENT
GROUP BY v.CANAL;

SELECT v.CLIENTE AS RAZON_SOCIAL, v.COD_CLIENT, s.NRO_SUCURSAL, s.DESC_SUCURSAL AS LOCAL,
       COUNT(DISTINCT v.N_COMP) AS COMP
FROM #V v
LEFT JOIN dbo.RO_T_SUCURSAL_CLIENTE s ON s.COD_CLIENT = v.COD_CLIENT
WHERE v.CANAL = 'FRANQUICIAS'
GROUP BY v.CLIENTE, v.COD_CLIENT, s.NRO_SUCURSAL, s.DESC_SUCURSAL
ORDER BY CASE WHEN s.NRO_SUCURSAL IS NULL THEN 0 ELSE 1 END, COMP DESC;
GO

-- Bloque 9: locales excluidos por no estar abiertos (HABILITADO_CONT = 0)
-- y cuántos comprobantes del período quedan fuera de la medición.
SELECT s.NRO_SUCURSAL, s.DESC_SUCURSAL, s.COD_CLIENT,
       COUNT(DISTINCT d.N_COMP) AS COMP_EXCLUIDOS
FROM dbo.RO_T_SUCURSAL_CLIENTE s
LEFT JOIN dbo.RO_T_PEDIDO_INGRESO p ON p.COD_CLIENT = s.COD_CLIENT
LEFT JOIN dbo.RO_T_DESPACHO_PEDIDOS d
  ON LTRIM(RTRIM(d.NRO_PEDIDO)) COLLATE DATABASE_DEFAULT = p.NRO_PEDIDO
 AND d.TALON_PED = p.TALON_PED
 AND d.ESTADO_DESPACHO IN ('EN TERMINO','FUERA DE PLAZO')
 AND d.FECHA_GUIA >= (SELECT DESDE FROM #P)
 AND d.FECHA_GUIA <  DATEADD(DAY, 1, (SELECT HASTA FROM #P))
WHERE s.HABILITADO_CONT = 0
GROUP BY s.NRO_SUCURSAL, s.DESC_SUCURSAL, s.COD_CLIENT
ORDER BY COMP_EXCLUIDOS DESC;
GO
