-- OPME Risk Output
-- Pulls OPME data for past 90 days at daily and site level
-- OPME = (obstructions / total_ejects) * 1,000,000 (parts per million)

WITH sc_info AS
  (
    select wh.region
		, wh.warehouse as site
		, floor.zone as floor
		, floor.customer||':'||floor.warehouse||':'||zone as kiva_system_key
        , floor.customer||'-'||floor.warehouse||'-'||zone as pt_ksk
		, wh.timezone
		, s.building_type
		, case when zone_type IN ('AGPACKAGESORT','AHPACKAGESORT') then 'Air Mezz Sort'
               when zone_type IN ('XDPACKAGESORT','GFPACKAGESORT') then 'GF Sort'
               when zone_type = 'SLPACKAGESORT' then 'Softlines Mezz Sort'
               when s.building_type = 'Gen11' and zone_type = 'SORTCENTER' then 'Gen11 Mezz Sort'
               when zone_type IN ('DSPACKAGESORT','SORTCENTER') then 'SC Mezz Sort'
          end as zone_type
		, floor.zone_status
        , floor.drive_type
        , s.go_live_date
	from "andes"."ar-performance-n-insights.common_zone_metadata" as floor
	join "andes"."ar-performance-n-insights.common_warehouse_metadata" as wh
		on floor.warehouse =wh.warehouse
	left join "andes"."ar-performance-n-insights.site_go_live_date" s on s.site = wh.warehouse
    where
    	zone_status = 'LIVE'
    	and zone_type in ('AGPACKAGESORT', 'AHPACKAGESORT', 'XDPACKAGESORT','GFPACKAGESORT',
    		'SLPACKAGESORT','SORTCENTER', 'DSPACKAGESORT')
  ),

-- Get total ejects for past 90 days
total_ejects as
	(
	 select 
	 	pt_sc_date
	 	, site
	 	, floor
	 	, kiva_system_key
	 	, sum(total_ejects) as total_ejects
	 from "andes"."ar-performance-n-insights.sc_daily_eject_metrics_md"
	 where pt_sc_date >= current_date - interval '90' day
	 	and agg_level = 'Zone'
	 group by 1, 2, 3, 4
	 having sum(total_ejects) > 0
	),

-- Get obstructions for past 90 days
obstructions as
	(
	 select date(from_unixtime(to_unixtime(obs.start_time), sc_info.timezone)) as pt_sc_date
  		, warehouse
  		, zone
  		, customer||'-'||warehouse||'-'||zone as pt_ksk
  		, customer||':'||warehouse||':'||zone as kiva_system_key
  		, sum(obstructions_count) as obstructions
	 from "andes"."ar-performance-n-insights.common_obstruction_metric_silver" obs
	 join sc_info
  		on obs.warehouse = sc_info.site and obs.zone = sc_info.floor
  	 where pt_ingestion_date >= current_date - interval '90' day
  	 group by 1,2,3,4,5
	),

-- Get OPME data for past 90 days at daily and site level
daily_site_opme as
	(
	 select 
	 	ej.pt_sc_date
	 	, ej.site
	 	, ej.floor
	 	, ej.kiva_system_key
	 	, coalesce(obs.obstructions, 0) as obstructions
	 	, ej.total_ejects
	 	, case 
	 		when ej.total_ejects > 0 then (coalesce(obs.obstructions, 0) * 1000000.0 / ej.total_ejects)
	 		else 0
	 	  end as opme
	 from total_ejects ej
	 left join obstructions obs
	 	on ej.kiva_system_key = obs.kiva_system_key
	 	and ej.pt_sc_date = obs.pt_sc_date
	),

-- Get historical total ejects (last year only)
historical_total_ejects as
	(
	 select 
	 	pt_sc_date
	 	, site
	 	, floor
	 	, kiva_system_key
	 	, sum(total_ejects) as total_ejects
	 from "andes"."ar-performance-n-insights.sc_daily_eject_metrics_md"
	 where year(pt_sc_date) = year(current_date) - 1
	 	and agg_level = 'Zone'
	 group by 1, 2, 3, 4
	 having sum(total_ejects) > 0
	),

-- Get historical obstructions (last year only)
historical_obstructions as
	(
	 select date(from_unixtime(to_unixtime(obs.start_time), sc_info.timezone)) as pt_sc_date
  		, warehouse
  		, zone
  		, customer||'-'||warehouse||'-'||zone as pt_ksk
  		, customer||':'||warehouse||':'||zone as kiva_system_key
  		, sum(obstructions_count) as obstructions
	 from "andes"."ar-performance-n-insights.common_obstruction_metric_silver" obs
	 join sc_info
  		on obs.warehouse = sc_info.site and obs.zone = sc_info.floor
  	 where year(pt_ingestion_date) = year(current_date) - 1
  	 group by 1,2,3,4,5
	),

-- Get historical data for percentile calculation (last year only)
historical_opme as
	(
	 select 
	 	ej.pt_sc_date
	 	, ej.site
	 	, ej.floor
	 	, ej.kiva_system_key
	 	, sc.building_type
	 	, coalesce(obs.obstructions, 0) as obstructions
	 	, ej.total_ejects
	 	, case 
	 		when ej.total_ejects > 0 then (coalesce(obs.obstructions, 0) * 1000000.0 / ej.total_ejects)
	 		else 0
	 	  end as opme
	 from historical_total_ejects ej
	 join sc_info sc
	 	on ej.kiva_system_key = sc.kiva_system_key
	 left join historical_obstructions obs
	 	on ej.kiva_system_key = obs.kiva_system_key
	 	and ej.pt_sc_date = obs.pt_sc_date
	),

-- Calculate percentiles by building_type across entire last year (inverted logic)
historical_percentiles as
	(
	 select 
	 	building_type
	 	, approx_percentile(opme, 0.95) as p05
	 	, approx_percentile(opme, 0.90) as p10
	 	, approx_percentile(opme, 0.75) as p25
	 	, approx_percentile(opme, 0.50) as p50
	 from historical_opme
	 group by building_type
	)

select 
	date(d.pt_sc_date) as report_date,
	sc.site as warehouse,
	sc.region,
	sc.building_type,
	sc.drive_type,
	'opme' as metric_name,
	'sortation' as solution_type,
	'test' as super_region,
	cast(d.opme as decimal(38,8)) as metric_value,
	cast(d.obstructions as decimal(38,8)) as numerator,
	cast(d.total_ejects as decimal(38,8)) as denominator,
	cast(1300 as smallint) as target_value,
	cast(p.p50 as decimal(38,8)) as bottom_50percentile,
	cast(p.p25 as decimal(38,8)) as bottom_25percentile,
	cast(p.p10 as decimal(38,8)) as bottom_10percentile,
	cast(p.p05 as decimal(38,8)) as bottom_5percentile,
	cast(null as decimal(38,8)) as percentile_score,
	cast(null as decimal(38,8)) as target_score,
	cast(null as decimal(38,8)) as metric_total_score,
	cast((year(current_date) - 1) as smallint) as percentile_basis,
	'output' as metric_type,
	'site' as agg_level
from daily_site_opme d
join sc_info sc
	on d.kiva_system_key = sc.kiva_system_key
left join historical_percentiles p
	on sc.building_type = p.building_type
where d.pt_sc_date < current_date
order by d.pt_sc_date desc, sc.site
