/* ============================================================================
   DIAGNÓSTICO: Franquicias que cumplen objetivo
   Premios / Supervisoras (6)  vs  Global "Facturación vs Objetivos" — Sales (8)

   Servidor: XL-APPS   Base: POWER_BI_CONTROL_FRANQUICIAS

   Fuentes:
     PREMIOS  → BI_T_ESTADISTICAS_VENTAS_FRANQUICIAS (tabla pre-calculada, FECHA = fin de mes)
                cumple si IMP_FACT > IMP_OBJ (estricto) — PremiosDB::conteosFranquiciaEmpresa()
     SALES    → BI_SALES_SUCURSALES + FP_ObjetivosFinalesDetalle (franquicias sin Tango)
                vs BI_OBJETIVOS_FRANQUICIAS — GlobalDashboardDB::getFacturacionPorSucursal()
                / getObjetivosPorSucursal(); nombre desde SUCURSALES_LAKERS.DESC_SUCURSAL

   Cambiar el mes en @desde / @hasta / @fin_mes.
   ============================================================================ */

DECLARE @desde   DATE = '2026-11-01';
DECLARE @hasta   DATE = '2026-12-01';   -- exclusivo
DECLARE @fin_mes DATE = '2026-11-30';   -- FECHA de BI_T_ESTADISTICAS_VENTAS_FRANQUICIAS

IF OBJECT_ID('tempdb..#sl') IS NOT NULL DROP TABLE #sl;
SELECT NRO_SUCURSAL, DESC_SUCURSAL, TANGO, HABILITADO, NRO_SUC_MADRE
INTO #sl
FROM OPENQUERY([XL-LAKERBIS], 'SELECT NRO_SUCURSAL, DESC_SUCURSAL, TANGO, HABILITADO, NRO_SUC_MADRE FROM LOCALES_LAKERS.DBO.SUCURSALES_LAKERS');

/* ── Lado PREMIOS (misma lógica que datosFranquicias(): 1 fila por sucursal+mes) ── */
;WITH premios AS (
    SELECT NRO_SUCURS, SUCURSAL, IMP_FACT, IMP_OBJ, CANT_FILAS
    FROM (
        SELECT NRO_SUCURS, SUCURSAL, IMP_FACT, IMP_OBJ,
               COUNT(*)     OVER (PARTITION BY NRO_SUCURS, FECHA) AS CANT_FILAS,
               ROW_NUMBER() OVER (PARTITION BY NRO_SUCURS, FECHA ORDER BY (SELECT NULL)) AS RN
        FROM BI_T_ESTADISTICAS_VENTAS_FRANQUICIAS
        WHERE FECHA = @fin_mes
    ) d
    WHERE RN = 1
),
/* ── Lado SALES ── */
fact AS (
    SELECT NRO_SUCURS, SUM(IMPORTE) AS FACT
    FROM (
        SELECT NRO_SUCURS, IMPORTE
        FROM BI_SALES_SUCURSALES WITH (NOLOCK)
        WHERE FECHA >= @desde AND FECHA < @hasta
        UNION ALL
        SELECT pv.idTango, fd.importeVentaReal
        FROM sistemas.dbo.FP_ObjetivosFinalesDetalle fd WITH (NOLOCK)
        JOIN sistemas.dbo.PuntosDeVenta pv WITH (NOLOCK) ON fd.idPOS = pv.id
        JOIN #sl sl ON pv.idTango = sl.NRO_SUCURSAL AND sl.HABILITADO = 1
        WHERE (sl.TANGO IS NULL OR sl.TANGO <> 1)
          AND fd.fecha >= @desde AND fd.fecha < @hasta
    ) x
    GROUP BY NRO_SUCURS
),
obj AS (
    SELECT NRO_SUCURSAL AS NRO_SUCURS, SUM(IMPORTE_OBJ) AS OBJ
    FROM BI_OBJETIVOS_FRANQUICIAS WITH (NOLOCK)
    WHERE FECHA >= @desde AND FECHA < @hasta
    GROUP BY NRO_SUCURSAL
),
sales AS (
    SELECT f.NRO_SUCURS, f.FACT, ISNULL(o.OBJ, 0) AS OBJ
    FROM fact f LEFT JOIN obj o ON o.NRO_SUCURS = f.NRO_SUCURS
)
SELECT
    COALESCE(p.NRO_SUCURS, s.NRO_SUCURS)              AS NRO_SUCURS,
    sl.NRO_SUC_MADRE, sl.HABILITADO, sl.TANGO,
    p.SUCURSAL                                        AS NOMBRE_PREMIOS,
    sl.DESC_SUCURSAL                                  AS NOMBRE_SALES,
    p.IMP_FACT                                        AS FACT_PREMIOS,
    s.FACT                                            AS FACT_SALES,
    p.IMP_OBJ                                         AS OBJ_PREMIOS,
    s.OBJ                                             AS OBJ_SALES,
    CASE WHEN p.IMP_FACT > p.IMP_OBJ AND NOT (p.IMP_FACT = 0 AND p.IMP_OBJ = 0) THEN 'SI' ELSE '' END AS CUMPLE_PREMIOS,
    CASE WHEN s.OBJ > 0 AND s.FACT >= s.OBJ THEN 'SI' ELSE '' END                                     AS CUMPLE_SALES,
    p.CANT_FILAS                                      AS FILAS_DUP_PREMIOS,
    CASE
        WHEN p.NRO_SUCURS IS NULL THEN 'FALTA EN PREMIOS'
        WHEN s.NRO_SUCURS IS NULL THEN 'FALTA EN SALES'
        WHEN ABS(ISNULL(p.IMP_FACT,0) - ISNULL(s.FACT,0)) > 1 THEN 'DIF FACTURACION'
        WHEN ABS(ISNULL(p.IMP_OBJ,0)  - ISNULL(s.OBJ,0))  > 1 THEN 'DIF OBJETIVO'
        ELSE ''
    END                                               AS DIFERENCIA
FROM premios p
FULL JOIN sales s ON s.NRO_SUCURS = p.NRO_SUCURS
LEFT JOIN #sl sl  ON sl.NRO_SUCURSAL = COALESCE(p.NRO_SUCURS, s.NRO_SUCURS)
ORDER BY CASE WHEN p.NRO_SUCURS IS NULL OR s.NRO_SUCURS IS NULL THEN 0 ELSE 1 END,
         COALESCE(sl.DESC_SUCURSAL, p.SUCURSAL);
