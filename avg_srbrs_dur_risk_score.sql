-- Average SRBRS Duration Risk Score
-- Calculates avg_srbrs_dur_min for past 90 days at daily and site level
-- avg_srbrs_dur_min = (total_srbrs_duration / srbrs_count) * 60 (convert hours to minutes)
-- Assigns risk score based on percentile thresholds and target
-- Gen11/Sort Center: uses building_type-specific percentiles + target score
-- Air Gateway/Softline: pctile_score = 0, only target score calculated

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

-- Get avg SRBRS duration data for past 90 days at daily and site level
daily_site_srbrs_dur as
	(
	 select 
	 	pt_sc_date
	 	, building as warehouse
	 	, sum(srbrs_count) as srbrs_count
	 	, sum(productive_hr) as productive_hr
	 	, sum(total_srbrs_duration) as total_srbrs_duration
	 	, case 
	 		when sum(srbrs_count) > 0 then (sum(total_srbrs_duration) / 60.0) / sum(srbrs_count)
	 		else 0
	 	  end as avg_srbrs_dur_min
	 from "andes"."ar-performance-n-insights.sc_hourly_srbrs_metrics"
	 where pt_sc_date >= current_date - interval '90' day
	 	and productive_hr = 1
	 group by 1, 2
	 having sum(srbrs_count) > 0
	),

-- Get historical data for percentile calculation (last year only)
historical_srbrs_dur as
	(
	 select 
	 	h.pt_sc_date
	 	, h.building as warehouse
	 	, sc.building_type
	 	, sum(h.srbrs_count) as srbrs_count
	 	, sum(h.productive_hr) as productive_hr
	 	, sum(h.total_srbrs_duration) as total_srbrs_duration
	 	, case 
	 		when sum(h.srbrs_count) > 0 then (sum(h.total_srbrs_duration) / 60.0) / sum(h.srbrs_count)
	 		else 0
	 	  end as avg_srbrs_dur_min
	 from "andes"."ar-performance-n-insights.sc_hourly_srbrs_metrics" h
	 left join (select distinct site, building_type from sc_info) sc
	 	on h.building = sc.site
	 where year(h.pt_sc_date) = year(current_date) - 1
	 	and h.productive_hr = 1
	 group by 1, 2, 3
	 having sum(h.srbrs_count) > 0
	),

-- Calculate percentiles by building_type across entire last year
historical_percentiles as
	(
	 select 
	 	building_type
	 	, approx_percentile(avg_srbrs_dur_min, 0.50) as p50
	 	, approx_percentile(avg_srbrs_dur_min, 0.75) as p75
	 	, approx_percentile(avg_srbrs_dur_min, 0.90) as p90
	 	, approx_percentile(avg_srbrs_dur_min, 0.95) as p95
	 from historical_srbrs_dur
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
	, d.srbrs_count
	, d.productive_hr
	, d.total_srbrs_duration
	, d.avg_srbrs_dur_min
	, p.p50 as percentile_50th
	, p.p75 as percentile_75th
	, p.p90 as percentile_90th
	, p.p95 as percentile_95th
	, case 
		-- Air Gateway and Softline: pctile_score = 0
		when sc.building_type in ('Air Gateway', 'Softline') then 0
		-- Gen11 and Sort Center: calculate based on building_type percentiles
		when sc.building_type in ('Gen11', 'Sort Center') then
			case 
				when d.avg_srbrs_dur_min <= p.p50 then 0
				when d.avg_srbrs_dur_min <= p.p75 then 1
				when d.avg_srbrs_dur_min <= p.p90 then 2.5
				when d.avg_srbrs_dur_min <= p.p95 then 4
				else 5
			end
		else 0
	  end as avg_srbrs_dur_pctile_score
	, 4 as target
	, (d.avg_srbrs_dur_min - 4) / 4.0 as pct_diff_from_target
	, case 
		when d.avg_srbrs_dur_min <= 4 then 0
		when (d.avg_srbrs_dur_min - 4) / 4.0 < 0.10 then 1
		when (d.avg_srbrs_dur_min - 4) / 4.0 < 0.25 then 2.5
		when (d.avg_srbrs_dur_min - 4) / 4.0 < 0.50 then 4
		else 5
	  end as avg_srbrs_dur_target_score
	, case 
		-- Air Gateway and Softline: only target score
		when sc.building_type in ('Air Gateway', 'Softline') then
			case 
				when d.avg_srbrs_dur_min <= 4 then 0
				when (d.avg_srbrs_dur_min - 4) / 4.0 < 0.10 then 1
				when (d.avg_srbrs_dur_min - 4) / 4.0 < 0.25 then 2.5
				when (d.avg_srbrs_dur_min - 4) / 4.0 < 0.50 then 4
				else 5
			end
		-- Gen11 and Sort Center: pctile_score + target_score
		when sc.building_type in ('Gen11', 'Sort Center') then
			(case 
				when d.avg_srbrs_dur_min <= p.p50 then 0
				when d.avg_srbrs_dur_min <= p.p75 then 1
				when d.avg_srbrs_dur_min <= p.p90 then 2.5
				when d.avg_srbrs_dur_min <= p.p95 then 4
				else 5
			end) + (case 
				when d.avg_srbrs_dur_min <= 4 then 0
				when (d.avg_srbrs_dur_min - 4) / 4.0 < 0.10 then 1
				when (d.avg_srbrs_dur_min - 4) / 4.0 < 0.25 then 2.5
				when (d.avg_srbrs_dur_min - 4) / 4.0 < 0.50 then 4
				else 5
			end)
		else 0
	  end as avg_srbrs_dur_total_score
from daily_site_srbrs_dur d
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
       'avg_srbrs_dur_min' as metric_name,
       'sortation' as solution_type,
       'test' as super_region,
       cast(avg_srbrs_dur_min as decimal(38,8)) as metric_value,
       cast((total_srbrs_duration / 60) as decimal(38,8)) as numerator,
       cast(srbrs_count as decimal(38,8)) as denominator,
       cast(target as smallint) as target_value,
       cast(percentile_50th as decimal(38,8)) as bottom_50percentile,
       cast(percentile_75th as decimal(38,8)) as bottom_25percentile,
       cast(percentile_90th as decimal(38,8)) as bottom_10percentile,
       cast(percentile_95th as decimal(38,8)) as bottom_5percentile,
       cast(avg_srbrs_dur_pctile_score as decimal(38,8)) as percentile_score,
       cast(avg_srbrs_dur_target_score as decimal(38,8)) as target_score,
       cast(avg_srbrs_dur_total_score as decimal(38,8)) as metric_total_score,
       cast((year(current_date) - 1) as smallint) as percentile_basis,
       'input' as metric_type,
       'site' as agg_level
from output1
where pt_sc_date < current_date
