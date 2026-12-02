USE [POWER_BI_CONTROL];
GO
-- ============================================================
-- 09b_t_articulos_no_pick.sql
-- RO_T_LOG_ARTICULOS_NO_PICK
-- Artículos que el equipo de logística NO pickea (material de campaña,
-- uniformes, gráficas): sus remitos se arman por fuera del circuito de
-- picking y no deben medirse como despacho.
--
-- Uso (RO_SP_DESPACHO): un comprobante cuyos artículos son TODOS de esta
-- tabla queda fuera de la eficacia de despacho. Un remito mixto (estos
-- ítems + mercadería) se sigue midiendo.
--
-- PATRON es un LIKE sobre COD_ARTICU (se compara con Modern_Spanish_CI_AI:
-- COD_ARTICU viene en Latin1_General_BIN). Para dar de baja un patrón,
-- ACTIVO = 0 (no borrar: queda el historial de la decisión).
--
-- Alta inicial 02/12/2026 (pedido de logística, confirmado con
-- logistica/sql/diag_despacho_no_pickeables.sql: 37 remitos de locales
-- propios, 51% en término, el atraso está en armar el remito).
--
-- Correr ANTES de 09_sp_despacho.sql. Re-ejecutable.
-- ============================================================

IF OBJECT_ID('dbo.RO_T_LOG_ARTICULOS_NO_PICK', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.RO_T_LOG_ARTICULOS_NO_PICK (
        PATRON      NVARCHAR(50)  NOT NULL PRIMARY KEY,
        GRUPO       NVARCHAR(50)  NOT NULL,
        DESCRIPCION NVARCHAR(200) NULL,
        MOTIVO      NVARCHAR(300) NULL,
        ACTIVO      BIT           NOT NULL DEFAULT 1,
        FECHA_ALTA  DATE          NOT NULL DEFAULT CAST(GETDATE() AS DATE)
    );
END;
GO

MERGE dbo.RO_T_LOG_ARTICULOS_NO_PICK AS t
USING (VALUES
    (N'XPAKUF-001%', N'UNIFORMES DAMA', N'UNIFORMES XL-DAMA'),
    (N'XPAKGR-%',    N'GRAFICAS',       N'GRAFICAS / VINILO/GRAFICA (XPAKGR-000..024)'),
    (N'SPAKGR-%',    N'GRAFICAS',       N'GRAFICAS VARIAS'),
    (N'XPAKTJ-010%', N'TARJETONES',     N'TARJETON DDM x250'),
    (N'XPAKVS-015%', N'TARJETONES',     N'TARJETON DIA DE LA MADRE *250'),
    (N'XPAKVS-021%', N'TARJETONES',     N'TARJETON NAVIDAD (*250)'),
    (N'XPAKVS-029%', N'TARJETONES',     N'TARJETON DISNEY (*50)'),
    (N'XP-PA-TDI%',  N'TARJETONES',     N'PACKAGING TARJETON C/DIRECCION'),
    (N'SP-PA-TDI%',  N'TARJETONES',     N'PACKAGING TARJETA C/DIRECCION')
) AS s (PATRON, GRUPO, DESCRIPCION)
ON t.PATRON = s.PATRON
WHEN NOT MATCHED THEN
    INSERT (PATRON, GRUPO, DESCRIPCION, MOTIVO, FECHA_ALTA)
    VALUES (s.PATRON, s.GRUPO, s.DESCRIPCION,
            N'No se pickean en el equipo: el remito se arma por fuera del circuito (pedido logística 02/12/2026)',
            '2026-12-02');
GO

SELECT * FROM dbo.RO_T_LOG_ARTICULOS_NO_PICK ORDER BY GRUPO, PATRON;
GO
