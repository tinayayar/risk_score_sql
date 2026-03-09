-- Robin Production Induct Rate Output
-- Pulls production induct rate data for past 90 days at daily and site level
-- prod_induct_rate = inductedpackages / (producing_duration / 3600000)
-- Higher is better, so uses inverted percentile logic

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

-- Get production induct rate data for past 90 days at daily and site level
daily_site_prod_indrt as
	(
	 select 
	 	pt_sc_date
	 	, warehouse
	 	, sum(inductedpackages) as inductedpackages
	 	, sum(producing_duration) as producing_duration
	 	, case 
	 		when sum(producing_duration) > 0 then sum(inductedpackages) / (sum(producing_duration) / 3600000.0)
	 		else 0
	 	  end as prod_induct_rate
	 from "andes"."ar-performance-n-insights.hourly_robin_metrics_md"
	 where pt_sc_date >= current_date - interval '90' day
	 group by 1, 2
	 having sum(producing_duration) > 0
	),

-- Get historical data for percentile calculation (last year only)
historical_prod_indrt as
	(
	 select 
	 	h.pt_sc_date
	 	, h.warehouse
	 	, sc.building_type
	 	, sum(h.inductedpackages) as inductedpackages
	 	, sum(h.producing_duration) as producing_duration
	 	, case 
	 		when sum(h.producing_duration) > 0 then sum(h.inductedpackages) / (sum(h.producing_duration) / 3600000.0)
	 		else 0
	 	  end as prod_induct_rate
	 from "andes"."ar-performance-n-insights.hourly_robin_metrics_md" h
	 left join (select distinct site, building_type from sc_info) sc
	 	on h.warehouse = sc.site
	 where year(h.pt_sc_date) = year(current_date) - 1
	 group by 1, 2, 3
	 having sum(h.producing_duration) > 0
	),

-- Calculate percentiles by building_type across entire last year (inverted logic - lower percentiles are worse)
historical_percentiles as
	(
	 select 
	 	building_type
	 	, approx_percentile(prod_induct_rate, 0.05) as p05
	 	, approx_percentile(prod_induct_rate, 0.10) as p10
	 	, approx_percentile(prod_induct_rate, 0.25) as p25
	 	, approx_percentile(prod_induct_rate, 0.50) as p50
	 from historical_prod_indrt
	 group by building_type
	)

select 
	date(d.pt_sc_date) as report_date,
	d.warehouse,
	sc.region,
	sc.building_type,
	sc.drive_type,
	'prod_induct_rate' as metric_name,
	'sortation' as solution_type,
	'test' as super_region,
	cast(d.prod_induct_rate as decimal(38,8)) as metric_value,
	cast(d.inductedpackages as decimal(38,8)) as numerator,
	cast((d.producing_duration / 3600000.0) as decimal(38,8)) as denominator,
	cast(450 as smallint) as target_value,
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
from daily_site_prod_indrt d
left join (select distinct site, region, building_type, drive_type from sc_info) sc
	on d.warehouse = sc.site
left join historical_percentiles p
	on sc.building_type = p.building_type
where d.pt_sc_date < current_date
order by d.pt_sc_date desc, d.warehouse
