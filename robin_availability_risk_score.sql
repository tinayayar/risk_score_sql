-- Robin Availability Risk Score
-- Calculates robin_avail for past 90 days at daily and site level
-- robin_avail = robin_ttl_uptime_mil_secs / robin_ttl_ppt_mil_secs * 100
-- Assigns risk score based on percentile thresholds and target
-- Gen11/Sort Center: uses building_type-specific percentiles + target score
-- Air Gateway/Softline: pctile_score = 0, only target score calculated
-- Note: For availability, HIGHER is better, so we use INVERSE percentiles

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

-- Get robin availability data for past 90 days at daily and site level
daily_site_robin_avail as
	(
	 select 
	 	pt_sc_date
	 	, warehouse
	 	, sum(sortedpackages) as sortedpackages
	 	, sum(inductedpackages) as inductedpackages
	 	, sum(uptime_duration) as robin_ttl_uptime_mil_secs
	 	, sum(planned_production_time) as robin_ttl_ppt_mil_secs
	 	, case 
	 		when sum(planned_production_time) > 0 then (sum(uptime_duration) * 100.0 / sum(planned_production_time))
	 		else 0
	 	  end as robin_avail_pct
	 from "andes"."ar-performance-n-insights.hourly_robin_metrics_md"
	 where pt_sc_date >= current_date - interval '90' day
	 	and warehouse != 'DEN5'
	 	and inductedpackages > 10
	 group by 1, 2
	),

-- Get historical data for percentile calculation (last year only)
historical_robin_avail as
	(
	 select 
	 	h.pt_sc_date
	 	, h.warehouse
	 	, sc.building_type
	 	, sum(h.sortedpackages) as sortedpackages
	 	, sum(h.inductedpackages) as inductedpackages
	 	, sum(h.uptime_duration) as robin_ttl_uptime_mil_secs
	 	, sum(h.planned_production_time) as robin_ttl_ppt_mil_secs
	 	, case 
	 		when sum(h.planned_production_time) > 0 then (sum(h.uptime_duration) * 100.0 / sum(h.planned_production_time))
	 		else 0
	 	  end as robin_avail_pct
	 from "andes"."ar-performance-n-insights.hourly_robin_metrics_md" h
	 left join (select distinct site, building_type from sc_info) sc
	 	on h.warehouse = sc.site
	 where year(h.pt_sc_date) = year(current_date) - 1
	 	and h.warehouse != 'DEN5'
	 	and h.inductedpackages > 10
	 group by 1, 2, 3
	),

-- Calculate percentiles by building_type across entire last year
historical_percentiles as
	(
	 select 
	 	building_type
	 	, approx_percentile(robin_avail_pct, 0.05) as p05
	 	, approx_percentile(robin_avail_pct, 0.10) as p10
	 	, approx_percentile(robin_avail_pct, 0.25) as p25
	 	, approx_percentile(robin_avail_pct, 0.50) as p50
	 from historical_robin_avail
	 where building_type in ('Gen11', 'Sort Center')
	 group by building_type
	),

-- Calculate risk scores based on percentile thresholds and target
output1 as
(
select
	d.pt_sc_date
	, d.warehouse
	, sc.region
	, sc.building_type
	, sc.drive_type
	, d.sortedpackages
	, d.inductedpackages
	, d.robin_ttl_uptime_mil_secs
	, d.robin_ttl_ppt_mil_secs
	, d.robin_avail_pct
	, p.p05 as percentile_5th
	, p.p10 as percentile_10th
	, p.p25 as percentile_25th
	, p.p50 as percentile_50th
	, case 
		-- Air Gateway and Softline: pctile_score = 0
		when sc.building_type in ('Air Gateway', 'Softline') then 0
		-- Gen11 and Sort Center: calculate based on building_type percentiles (inverse logic)
		when sc.building_type in ('Gen11', 'Sort Center') then
			case 
				when d.robin_avail_pct >= p.p50 then 0
				when d.robin_avail_pct >= p.p25 then 1
				when d.robin_avail_pct >= p.p10 then 2.5
				when d.robin_avail_pct >= p.p05 then 4
				else 5
			end
		else 0
	  end as robin_avail_pctile_score
	, 95 as target
	, (95 - d.robin_avail_pct) / 95.0 as pct_diff_from_target
	, case 
		when d.robin_avail_pct >= 95 then 0
		when (95 - d.robin_avail_pct) / 95.0 < 0.10 then 1
		when (95 - d.robin_avail_pct) / 95.0 < 0.25 then 2.5
		when (95 - d.robin_avail_pct) / 95.0 < 0.50 then 4
		else 5
	  end as robin_avail_target_score
	, case 
		-- Air Gateway and Softline: only target score
		when sc.building_type in ('Air Gateway', 'Softline') then
			case 
				when d.robin_avail_pct >= 95 then 0
				when (95 - d.robin_avail_pct) / 95.0 < 0.10 then 1
				when (95 - d.robin_avail_pct) / 95.0 < 0.25 then 2.5
				when (95 - d.robin_avail_pct) / 95.0 < 0.50 then 4
				else 5
			end
		-- Gen11 and Sort Center: pctile_score + target_score
		when sc.building_type in ('Gen11', 'Sort Center') then
			(case 
				when d.robin_avail_pct >= p.p50 then 0
				when d.robin_avail_pct >= p.p25 then 1
				when d.robin_avail_pct >= p.p10 then 2.5
				when d.robin_avail_pct >= p.p05 then 4
				else 5
			end) + (case 
				when d.robin_avail_pct >= 95 then 0
				when (95 - d.robin_avail_pct) / 95.0 < 0.10 then 1
				when (95 - d.robin_avail_pct) / 95.0 < 0.25 then 2.5
				when (95 - d.robin_avail_pct) / 95.0 < 0.50 then 4
				else 5
			end)
		else 0
	  end as robin_avail_total_score
from daily_site_robin_avail d
left join (select distinct site, region, building_type, drive_type from sc_info) sc
	on d.warehouse = sc.site
left join historical_percentiles p
	on sc.building_type = p.building_type
order by d.pt_sc_date desc, d.warehouse
)
select date(pt_sc_date) as report_date,
       warehouse,
       region,
       building_type,
       drive_type,
       'robin_avail_pct' as metric_name,
       'sortation' as solution_type,
       'test' as super_region,
       cast(robin_avail_pct as decimal(38,8)) as metric_value,
       cast(robin_ttl_uptime_mil_secs as decimal(38,8)) as numerator,
       cast(robin_ttl_ppt_mil_secs as decimal(38,8)) as denominator,
       cast(target as smallint) as target_value,
       cast(percentile_50th as decimal(38,8)) as bottom_50percentile,
       cast(percentile_25th as decimal(38,8)) as bottom_25percentile,
       cast(percentile_10th as decimal(38,8)) as bottom_10percentile,
       cast(percentile_5th as decimal(38,8)) as bottom_5percentile,
       cast(robin_avail_pctile_score as decimal(38,8)) as percentile_score,
       cast(robin_avail_target_score as decimal(38,8)) as target_score,
       cast(robin_avail_total_score as decimal(38,8)) as metric_total_score,
       cast((year(current_date) - 1) as smallint) as percentile_basis,
       'input' as metric_type,
       'site' as agg_level
from output1
where pt_sc_date < current_date
