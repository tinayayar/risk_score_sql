-- Ops Recirc Data Output
-- Pulls ops_recirc data for past 90 days at daily and site level
-- ops_recirc_pct = recirc_ops / (recirc_ops + ejected_dest) * 100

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

-- Get ops recirc data for past 90 days at daily and site level
daily_site_ops_recirc as
	(
	 select
	 	pt_sc_date
	 	, building as warehouse
	 	, recirc.region
	 	, sum(ejected_recirc) as recirc_ops
	 	, sum(ejected_dest) as ejected_dest
	 	, case 
	 		when (sum(ejected_recirc) + sum(ejected_dest)) > 0 
	 		then (sum(ejected_recirc) * 100.0 / (sum(ejected_recirc) + sum(ejected_dest)))
	 		else 0
	 	  end as ops_recirc_pct
	 from "andes"."ar-performance-n-insights.sc_daily_package_sortation_metric" recirc
	 inner join sc_info
	 	on sc_info.site = recirc.building
	 where pt_sc_date >= current_date - interval '90' day
	 	and sortkey is not null
	 group by 1, 2, 3
	 having sum(ejected_dest) > 0
	),

-- Get historical data for percentile calculation (last year only)
historical_ops_recirc as
	(
	 select
	 	pt_sc_date
	 	, building as warehouse
	 	, recirc.region
	 	, sc.building_type
	 	, sum(ejected_recirc) as recirc_ops
	 	, sum(ejected_dest) as ejected_dest
	 	, case 
	 		when (sum(ejected_recirc) + sum(ejected_dest)) > 0 
	 		then (sum(ejected_recirc) * 100.0 / (sum(ejected_recirc) + sum(ejected_dest)))
	 		else 0
	 	  end as ops_recirc_pct
	 from "andes"."ar-performance-n-insights.sc_daily_package_sortation_metric" recirc
	 inner join (select distinct site, region, building_type from sc_info) sc
	 	on sc.site = recirc.building
	 where year(pt_sc_date) = year(current_date) - 1
	 	and sortkey is not null
	 group by 1, 2, 3, 4
	 having sum(ejected_dest) > 0
	),

-- Calculate percentiles by building_type across entire last year
historical_percentiles as
	(
	 select 
	 	building_type
	 	, approx_percentile(ops_recirc_pct, 0.95) as p05
	 	, approx_percentile(ops_recirc_pct, 0.90) as p10
	 	, approx_percentile(ops_recirc_pct, 0.75) as p25
	 	, approx_percentile(ops_recirc_pct, 0.50) as p50
	 from historical_ops_recirc
	 group by building_type
	)

select 
	date(d.pt_sc_date) as report_date,
	d.warehouse,
	d.region,
	sc.building_type,
	sc.drive_type,
	'ops_recirc_pct' as metric_name,
	'sortation' as solution_type,
	'test' as super_region,
	cast(d.ops_recirc_pct as decimal(38,8)) as metric_value,
	cast(d.recirc_ops as decimal(38,8)) as numerator,
	cast((d.recirc_ops + d.ejected_dest) as decimal(38,8)) as denominator,
	cast(5 as smallint) as target_value,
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
from daily_site_ops_recirc d
left join (select distinct site, region, building_type, drive_type from sc_info) sc
	on d.warehouse = sc.site
left join historical_percentiles p
	on sc.building_type = p.building_type
where d.pt_sc_date < current_date
order by d.pt_sc_date desc, d.warehouse
