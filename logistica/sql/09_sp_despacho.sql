USE [POWER_BI_CONTROL];
GO
-- ============================================================
-- 09_sp_despacho.sql
-- RO_SP_DESPACHO
-- Área 6b: Eficacia de despacho. Fuente: RO_T_DESPACHO_PEDIDOS.
--
-- Definiciones (27/11/2026: solo se mide lo despachado):
--   Despachado = ESTADO_DESPACHO IN ('EN TERMINO','FUERA DE PLAZO'),
--     que son los únicos estados con FECHA_GUIA. Entra al período por
--     FECHA_GUIA. Un comprobante entra a la medición el día que se despacha
--     y no se mueve más de mes.
--     Los DEMORADO (vencidos sin guía) ya NO entran en la eficacia: se ven
--     en Planificación → "Pedidos demorados".
--     Los PENDIENTE con guía (137 comprobantes, ene-2025 a nov-2026) tampoco
--     entran: no tienen PROX_DESPACHO, así que no hay fecha comprometida
--     contra la cual medirlos (verificado el 27/11/2026).
--   Eficacia = comprobantes EN TERMINO / comprobantes despachados.
--   Desvío (días) = DATEDIFF(día, FECHA_GUIA, PROX_DESPACHO) → negativo = tarde.
--   Atraso prom. = promedio del desvío, solo de los FUERA DE PLAZO.
--   Unidad de medida: comprobante (N_COMP), no pedido. Un remito con varios
--     pedidos es FUERA DE PLAZO si alguno lo es; su desvío es el peor (#COMP).
--     Los promedios son por comprobante, no por fila.
--
--   Vencidos sin despachar (RS5/RS6 + COMP_VENCIDOS_SIN_DESP): se siguen
--     devolviendo, pero el front los tiene ocultos. No entran en la eficacia.
--     Universo = DEMORADO con PROX_DESPACHO en el rango; DIAS usa HOY.
--
--   Corte de las 12 hs (30/11/2026): PROX_DESPACHO viene del ETL y no
--     mira la hora de ingreso. Un pedido que entra a las 12:00 o después y
--     cuyo despacho del cronograma cae a <= @DIAS_CORTE días HÁBILES (ej.
--     martes 16 hs -> jueves = 2; viernes 16 hs -> lunes = 1) no llega a esa
--     salida: se mide contra la siguiente salida del cronograma del cliente
--     = PROX_AJ: primer día hábil posterior a PROX_DESPACHO que sea día de
--     salida en RO_T_CRONO_DESPACHO (copia local de LAKER_SA.dbo.
--     RO_FECHA_DESPACHO_CRONO_NORMAL que hace el sync; por COD_CLIENT; ej.
--     Unicenter martes y viernes: lunes 14 hs -> martes no llega -> viernes).
--     Cliente sin cronograma en Tango (código cambiado, ej. FRUSHA vs FRUSH;
--     mayoristas): días de salida deducidos del historial = días de la
--     semana que fueron PROX_DESPACHO en >= 3 semanas distintas de los
--     últimos 90 días. Sin historial suficiente: PROX_DESPACHO + 7.
--     Días hábiles DE LOGÍSTICA (#CAL): RO_T_CALENDARIO.DIA_LABORAL, más los
--     feriados de lunes a viernes en que hubo despachos (>= 20 comprobantes
--     con guía). Ej. 09/11 y 11/11/2026 figuran como feriado pero logística
--     trabajó (decisión 30/11/2026: no se toca el calendario general).
--     Ingreso en día no hábil (sábado, domingo, feriado): cuenta como
--     ingresado a las 00:00 del siguiente día hábil, o sea antes del corte
--     (ej. domingo 13 hs -> lunes 00:00: llega a la salida del martes).
--     Solo puede pasar FUERA DE PLAZO -> EN TERMINO y DEMORADO -> fuera del
--     listado de vencidos; nunca empeora un estado. CORTE = 1 marca las filas
--     corridas. Hora de ingreso: RO_T_PEDIDO_INGRESO (GVA21.FECHA_INGRESO +
--     HORA_INGRESO de Tango, ver 09a_sync_pedido_ingreso.sql), que este SP
--     sincroniza al empezar. Pedido sin hora conocida → la regla no se aplica.
--
-- Nota: el tablero ya no coincide con la medida DAX EFICACIA DESPACHO de
--   Power BI, que sigue contando DEMORADO en el denominador (decisión 27/11/2026).
-- ============================================================

IF OBJECT_ID('dbo.RO_SP_DESPACHO','P') IS NOT NULL
    DROP PROCEDURE dbo.RO_SP_DESPACHO;
GO

CREATE PROCEDURE dbo.RO_SP_DESPACHO
    @FECHA_DESDE DATE,
    @FECHA_HASTA DATE,
    @CANAL   NVARCHAR(100) = NULL,       -- NULL = todos
    @CLIENTE NVARCHAR(200) = NULL,       -- NULL = todos
    @TIPO    NVARCHAR(50)  = NULL        -- NULL = todos los tipos de remisión
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @HOY DATE = CAST(GETDATE() AS DATE);
    -- Rango semiabierto [desde, hasta+1): no pierde el último día si las fechas traen hora.
    DECLARE @HASTA_EXCL DATE = DATEADD(DAY, 1, @FECHA_HASTA);

    -- Corte horario (ver encabezado)
    DECLARE @HORA_CORTE TIME = '12:00';
    DECLARE @DIAS_CORTE INT  = 2;

    -- Trae de Tango los pedidos cargados desde la última corrida. Si falla,
    -- sigue con lo que ya hay en la tabla.
    BEGIN TRY
        EXEC dbo.RO_SP_SYNC_PEDIDO_INGRESO @SILENCIOSO = 1;
    END TRY
    BEGIN CATCH
    END CATCH;

    -- ── Días hábiles de logística ─────────────────────────────────────────
    -- Rango: desde 60 días antes del universo de #D (ingresos previos a la
    -- guía) hasta 60 días después de hoy (salidas futuras de los DEMORADO).
    DECLARE @CAL_DESDE DATE = DATEFROMPARTS(YEAR(@FECHA_HASTA) - 1, 1, 1);
    IF @FECHA_DESDE < @CAL_DESDE SET @CAL_DESDE = @FECHA_DESDE;
    SET @CAL_DESDE = DATEADD(DAY, -60, @CAL_DESDE);
    DECLARE @CAL_HASTA DATE = DATEADD(DAY, 60, CASE WHEN @FECHA_HASTA > @HOY THEN @FECHA_HASTA ELSE @HOY END);

    SELECT k.FECHA, k.DIA_SEMANA,
           CAST(CASE WHEN k.DIA_LABORAL = 1 OR g.N >= 20 THEN 1 ELSE 0 END AS BIT) AS LAB
    INTO #CAL
    FROM dbo.RO_T_CALENDARIO k
    OUTER APPLY (
        -- Solo se cuenta en feriados de lunes a viernes
        SELECT COUNT(DISTINCT g.N_COMP) AS N
        FROM dbo.RO_T_DESPACHO_PEDIDOS g
        WHERE k.DIA_LABORAL = 0 AND k.DIA_SEMANA BETWEEN 2 AND 6
          AND g.FECHA_GUIA >= k.FECHA AND g.FECHA_GUIA < DATEADD(DAY, 1, k.FECHA)
    ) g
    WHERE k.FECHA BETWEEN @CAL_DESDE AND @CAL_HASTA;
    CREATE UNIQUE CLUSTERED INDEX IX_CAL ON #CAL (FECHA);

    -- ── Días de salida por cliente ───────────────────────────────────────
    -- Cronograma de Tango + deducido del historial para quien no figura.
    SELECT COD_CLIENT, DIA_SEMANA
    INTO #CRONO
    FROM dbo.RO_T_CRONO_DESPACHO;

    INSERT INTO #CRONO (COD_CLIENT, DIA_SEMANA)
    SELECT p.COD_CLIENT, k.DIA_SEMANA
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
    CREATE UNIQUE CLUSTERED INDEX IX_CRONO ON #CRONO (COD_CLIENT, DIA_SEMANA);

    -- RO_T_DESPACHO_PEDIDOS no tiene tipo de remisión: sale del pedido en
    -- BI_EFICIENCIA_LOGISTICA (un pedido tiene un solo tipo).
    -- Acotado a lo que se usa: el rango y la evolución (desde el 1-ene del año anterior).
    -- PROX_DESPACHO se mantiene solo para los vencidos sin despachar (ocultos).
    DECLARE @MIN DATE = DATEFROMPARTS(YEAR(@FECHA_HASTA) - 1, 1, 1);
    IF @FECHA_DESDE < @MIN SET @MIN = @FECHA_DESDE;

    -- DEMORADO se trae con 7 días de margen hacia atrás (+7 es el corrimiento
    -- máximo: con cronograma la salida siguiente cae dentro de la semana): con el corte su
    -- PROX_AJ puede caer dentro del rango; #DEM filtra después por PROX_AJ.
    SELECT d.*,
        ing.ING_TANGO,
        aj.CORTE,
        aj.PROX_AJ,
        CASE
            WHEN aj.CORTE = 1 AND d.ESTADO_DESPACHO = 'FUERA DE PLAZO'
                 AND DATEDIFF(DAY, d.FECHA_GUIA, aj.PROX_AJ) >= 0 THEN 'EN TERMINO'
            WHEN aj.CORTE = 1 AND d.ESTADO_DESPACHO = 'DEMORADO'
                 AND aj.PROX_AJ >= @HOY                            THEN 'PENDIENTE'
            ELSE d.ESTADO_DESPACHO
        END AS ESTADO_AJ
    INTO #D
    FROM dbo.RO_T_DESPACHO_PEDIDOS d
    OUTER APPLY (
        SELECT p.FECHA_HORA_INGRESO AS ING_TANGO, p.COD_CLIENT
        FROM dbo.RO_T_PEDIDO_INGRESO p
        WHERE p.NRO_PEDIDO = LTRIM(RTRIM(d.NRO_PEDIDO)) COLLATE DATABASE_DEFAULT
          AND p.TALON_PED  = d.TALON_PED
    ) ing
    -- Ingreso efectivo: si entró en día no hábil, 00:00 del siguiente hábil.
    -- Sin fila en #CAL (fuera del rango) queda el ingreso real.
    OUTER APPLY (
        SELECT CASE WHEN cal.LAB = 0 THEN sig.FECHA ELSE ing.ING_TANGO END AS ING_EF
        FROM #CAL cal
        OUTER APPLY (
            SELECT TOP 1 CAST(k.FECHA AS DATETIME) AS FECHA
            FROM #CAL k
            WHERE k.FECHA > cal.FECHA AND k.LAB = 1
            ORDER BY k.FECHA
        ) sig
        WHERE cal.FECHA = CAST(ing.ING_TANGO AS DATE)
    ) ef
    CROSS APPLY (SELECT ISNULL(ef.ING_EF, ing.ING_TANGO) AS ING_EF) ie
    -- Días hábiles desde el ingreso (excluido) hasta la salida (incluida).
    OUTER APPLY (
        SELECT COUNT(*) AS HAB
        FROM #CAL k
        WHERE k.FECHA >  CAST(ie.ING_EF AS DATE)
          AND k.FECHA <= CAST(d.PROX_DESPACHO AS DATE)
          AND k.LAB = 1
    ) h
    CROSS APPLY (
        SELECT CASE WHEN CAST(ie.ING_EF AS TIME) >= @HORA_CORTE
                     AND CAST(d.PROX_DESPACHO AS DATE) >= CAST(ie.ING_EF AS DATE)
                     AND h.HAB <= @DIAS_CORTE
                    THEN 1 ELSE 0 END AS CORTE
    ) c
    -- Próxima salida del cronograma del cliente después de PROX_DESPACHO
    -- (salteando feriados). Solo se busca si hay corte.
    OUTER APPLY (
        SELECT TOP 1 CAST(k.FECHA AS DATETIME) AS FECHA
        FROM #CAL k
        JOIN #CRONO cr ON cr.DIA_SEMANA = k.DIA_SEMANA
        WHERE c.CORTE = 1
          AND cr.COD_CLIENT = ing.COD_CLIENT
          AND k.FECHA >  CAST(d.PROX_DESPACHO AS DATE)
          AND k.FECHA <= DATEADD(DAY, 14, CAST(d.PROX_DESPACHO AS DATE))
          AND k.LAB = 1
        ORDER BY k.FECHA
    ) nx
    CROSS APPLY (
        SELECT c.CORTE,
               CASE WHEN c.CORTE = 1 THEN ISNULL(nx.FECHA, DATEADD(DAY, 7, d.PROX_DESPACHO))
                    ELSE d.PROX_DESPACHO END AS PROX_AJ
    ) aj
    WHERE (d.FECHA_GUIA >= @MIN
           OR (d.ESTADO_DESPACHO = 'DEMORADO' AND d.PROX_DESPACHO >= DATEADD(DAY, -7, @FECHA_DESDE) AND d.PROX_DESPACHO < @HASTA_EXCL))
      AND (@CANAL   IS NULL OR d.CANAL   = @CANAL)
      AND (@CLIENTE IS NULL OR d.CLIENTE = @CLIENTE)
      AND (@TIPO    IS NULL OR EXISTS (
            SELECT 1 FROM dbo.BI_EFICIENCIA_LOGISTICA e
            WHERE e.NRO_PEDIDO = d.NRO_PEDIDO
              AND e.TALON_PED  = d.TALON_PED
              AND e.TIPO_FACTURACION = @TIPO))
    OPTION (RECOMPILE);   -- plan según @CANAL/@CLIENTE/@TIPO reales

    -- ── Despachados a nivel COMPROBANTE (una fila por N_COMP) ─────────────
    -- La tabla tiene una fila por pedido dentro del remito. Un remito con varios
    -- pedidos puede tener fechas comprometidas distintas, y entonces mezcla
    -- EN TERMINO y FUERA DE PLAZO (131 comprobantes en 2026, verificado el
    -- 27/11/2026: mismo cliente, misma guía). Regla: si una fila está FUERA DE
    -- PLAZO, todo el comprobante lo está. El desvío es el de la fila más atrasada.
    -- Cubre el rango y la evolución.
    SELECT
        N_COMP,
        MAX(CLIENTE)    AS CLIENTE,
        MAX(CANAL)      AS CANAL,
        MIN(FECHA_GUIA) AS FECHA_GUIA,
        CASE WHEN MAX(CASE WHEN ESTADO_AJ = 'FUERA DE PLAZO' THEN 1 ELSE 0 END) = 1
             THEN 'FUERA DE PLAZO' ELSE 'EN TERMINO' END       AS ESTADO_DESPACHO,
        MIN(DATEDIFF(DAY, FECHA_GUIA, PROX_AJ))                AS DESVIO
    INTO #COMP
    FROM #D
    WHERE ESTADO_AJ IN ('EN TERMINO','FUERA DE PLAZO')
      AND FECHA_GUIA >= @MIN
    GROUP BY N_COMP;

    -- ── Universo "despachados" del rango (KPIs, canal, cliente) ───────────
    SELECT *
    INTO #DESP
    FROM #COMP
    WHERE FECHA_GUIA >= @FECHA_DESDE AND FECHA_GUIA < @HASTA_EXCL;

    -- ── Vencidos sin despachar (oculto en el front; no entra en la eficacia) ─
    SELECT
        CLIENTE, CANAL, NRO_PEDIDO, N_COMP, PROX_AJ AS PROX_DESPACHO, FECHA_GUIA,
        ESTADO_AJ AS ESTADO_DESPACHO, CORTE,
        DATEDIFF(DAY, @HOY, PROX_AJ) AS DIAS
    INTO #DEM
    FROM #D
    WHERE ESTADO_AJ = 'DEMORADO'
      AND PROX_AJ >= @FECHA_DESDE AND PROX_AJ < @HASTA_EXCL;

    -- ── Result set 1: KPIs totales ────────────────────────────────────────
    SELECT
        CAST(
            (SELECT CAST(COUNT(DISTINCT CASE WHEN ESTADO_DESPACHO = 'EN TERMINO' THEN N_COMP END) AS FLOAT)
                  / NULLIF(COUNT(DISTINCT N_COMP), 0)
             FROM #DESP)
        AS DECIMAL(10,4))                                                              AS EFICACIA,
        (SELECT COUNT(DISTINCT N_COMP) FROM #DESP)                                     AS COMP_DESPACHADOS,
        (SELECT COUNT(DISTINCT CASE WHEN ESTADO_DESPACHO = 'FUERA DE PLAZO' THEN N_COMP END) FROM #DESP) AS COMP_FUERA_PLAZO,
        (SELECT AVG(CAST(DESVIO AS FLOAT)) FROM #DESP)                                 AS DESVIO_PROM_GUIA,
        (SELECT AVG(CAST(DESVIO AS FLOAT)) FROM #DESP WHERE ESTADO_DESPACHO = 'FUERA DE PLAZO') AS ATRASO_PROM_FUERA_PLAZO,
        -- Ocultos en el front
        (SELECT COUNT(DISTINCT N_COMP) FROM #DEM)                                      AS COMP_VENCIDOS_SIN_DESP,
        (SELECT AVG(CAST(DIAS AS FLOAT)) FROM #DEM)                                    AS DIAS_PROM_VENCIDOS,
        CAST(0.95 AS DECIMAL(5,2))                                                     AS META;

    -- ── Result set 2: eficacia por canal ──────────────────────────────────
    SELECT
        CANAL,
        COUNT(DISTINCT CASE WHEN ESTADO_DESPACHO = 'EN TERMINO' THEN N_COMP END) AS ENTERMINO,
        COUNT(DISTINCT N_COMP)                                                   AS TOTAL,
        CAST(
            CAST(COUNT(DISTINCT CASE WHEN ESTADO_DESPACHO = 'EN TERMINO' THEN N_COMP END) AS FLOAT)
            / NULLIF(COUNT(DISTINCT N_COMP), 0)
        AS DECIMAL(10,4))                                                        AS EFICACIA
    FROM #DESP
    GROUP BY CANAL
    ORDER BY CANAL;

    -- ── Result set 3: eficacia por cliente (apertura) ─────────────────────
    SELECT TOP 500
        CLIENTE,
        COUNT(DISTINCT N_COMP)                                                   AS TOTAL,
        COUNT(DISTINCT CASE WHEN ESTADO_DESPACHO = 'EN TERMINO' THEN N_COMP END) AS ENTERMINO,
        CAST(
            CAST(COUNT(DISTINCT CASE WHEN ESTADO_DESPACHO = 'EN TERMINO' THEN N_COMP END) AS FLOAT)
            / NULLIF(COUNT(DISTINCT N_COMP), 0)
        AS DECIMAL(10,4))                                                        AS EFICACIA,
        AVG(CAST(DESVIO AS FLOAT))                                               AS DESVIO_PROM
    FROM #DESP
    GROUP BY CLIENTE
    ORDER BY EFICACIA ASC, TOTAL DESC;

    -- ── Result set 4: despachados fuera de plazo, por pedido ──────────────
    -- A nivel fila (pedido dentro del remito): se listan solo los pedidos que
    -- salieron tarde, no los que salieron a tiempo en el mismo comprobante.
    -- PROX_DESPACHO = fecha comprometida ya ajustada por el corte; la del
    -- cronograma va en PROX_DESPACHO_ORIG y CORTE = 1 marca las corridas.
    SELECT TOP 500
        CLIENTE,
        NRO_PEDIDO,
        N_COMP,
        CAST(PROX_AJ       AS DATE) AS PROX_DESPACHO,
        CAST(PROX_DESPACHO AS DATE) AS PROX_DESPACHO_ORIG,
        CORTE,
        ING_TANGO AS FECHA_HORA_INGRESO,
        CAST(FECHA_GUIA    AS DATE) AS FECHA_GUIA,
        ESTADO_AJ AS ESTADO_DESPACHO,
        DATEDIFF(DAY, FECHA_GUIA, PROX_AJ) AS DESVIO
    FROM #D
    WHERE ESTADO_AJ = 'FUERA DE PLAZO'
      AND FECHA_GUIA >= @FECHA_DESDE AND FECHA_GUIA < @HASTA_EXCL
    ORDER BY DESVIO ASC;

    -- ── Result set 5: vencidos sin despachar por cliente (oculto) ─────────
    SELECT TOP 500
        CLIENTE,
        AVG(CAST(DIAS AS FLOAT))      AS DIAS_PROM,
        COUNT(DISTINCT NRO_PEDIDO)    AS PEDIDOS
    FROM #DEM
    GROUP BY CLIENTE
    ORDER BY DIAS_PROM ASC;

    -- ── Result set 6: vencidos sin despachar por pedido (oculto) ──────────
    SELECT TOP 500
        CLIENTE,
        NRO_PEDIDO,
        N_COMP,
        CAST(PROX_DESPACHO AS DATE) AS PROX_DESPACHO,
        CAST(FECHA_GUIA    AS DATE) AS FECHA_GUIA,
        ESTADO_DESPACHO,
        DIAS
    FROM #DEM
    ORDER BY DIAS ASC;

    -- ── Result set 7: evolución mensual por FECHA_GUIA (año actual + anterior)
    DECLARE @EVOL_DESDE DATE = DATEFROMPARTS(YEAR(@FECHA_HASTA) - 1, 1, 1);
    DECLARE @EVOL_HASTA DATE = DATEFROMPARTS(YEAR(@FECHA_HASTA) + 1, 1, 1);

    -- Meses con carga completa en la tabla. La tabla tiene un hueco: ago-2025
    -- parcial, sep-2025 con 15 comprobantes, vacía de oct-2025 al 28/10/2026 y
    -- oct-2026 con solo 3 días (verificado el 27/11/2026). Un mes se muestra si
    -- la tabla SIN FILTROS tiene ≥ 300 comprobantes despachados ese mes (lo
    -- normal es ~2.400–4.200). El umbral mide cobertura de carga, no volumen
    -- filtrado: así un canal o cliente chico no pierde sus meses. El mes en
    -- curso se muestra siempre.
    DECLARE @MIN_COMP_MES INT = 300;

    SELECT YEAR(FECHA_GUIA) AS ANIO, MONTH(FECHA_GUIA) AS MES
    INTO #MES_OK
    FROM dbo.RO_T_DESPACHO_PEDIDOS
    WHERE ESTADO_DESPACHO IN ('EN TERMINO','FUERA DE PLAZO')
      AND FECHA_GUIA >= @EVOL_DESDE AND FECHA_GUIA < @EVOL_HASTA
    GROUP BY YEAR(FECHA_GUIA), MONTH(FECHA_GUIA)
    HAVING COUNT(DISTINCT N_COMP) >= @MIN_COMP_MES
        OR (YEAR(FECHA_GUIA) = YEAR(@HOY) AND MONTH(FECHA_GUIA) = MONTH(@HOY));

    SELECT
        YEAR(FECHA_GUIA)  AS ANIO,
        MONTH(FECHA_GUIA) AS MES,
        COUNT(DISTINCT CASE WHEN ESTADO_DESPACHO = 'EN TERMINO' THEN N_COMP END) AS ENTERMINO,
        COUNT(DISTINCT N_COMP)                                                   AS TOTAL,
        CAST(
            CAST(COUNT(DISTINCT CASE WHEN ESTADO_DESPACHO = 'EN TERMINO' THEN N_COMP END) AS FLOAT)
            / NULLIF(COUNT(DISTINCT N_COMP), 0)
        AS DECIMAL(10,4))                                                        AS EFICACIA
    FROM #COMP c
    WHERE FECHA_GUIA >= @EVOL_DESDE AND FECHA_GUIA < @EVOL_HASTA
      AND EXISTS (SELECT 1 FROM #MES_OK m
                  WHERE m.ANIO = YEAR(c.FECHA_GUIA) AND m.MES = MONTH(c.FECHA_GUIA))
    GROUP BY YEAR(FECHA_GUIA), MONTH(FECHA_GUIA)
    ORDER BY ANIO, MES;

    DROP TABLE #MES_OK;
    DROP TABLE #DESP;
    DROP TABLE #COMP;
    DROP TABLE #DEM;
    DROP TABLE #D;
    DROP TABLE #CAL;
    DROP TABLE #CRONO;
END;
GO
