-- MEP (Misroute Error Percentage / OPME) Risk Score
-- Calculates mep_pct for past 90 days at daily and site level
-- MEP = mepcount / (mepcount + inductedpackages) * 100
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

-- Get MEP data for past 90 days at daily and site level
daily_site_mep as
	(
	 select 
	 	pt_sc_date
	 	, warehouse
	 	, sum(mepcount) as mep_count
	 	, sum(inductedpackages) as inducted_packages
	 	, case 
	 		when (sum(mepcount) + sum(inductedpackages)) > 0 then (sum(mepcount) * 100.0 / (sum(mepcount) + sum(inductedpackages)))
	 		else 0
	 	  end as mep_pct
	 from "andes"."ar-performance-n-insights.hourly_robin_metrics_md"
	 where pt_sc_date >= current_date - interval '90' day
	 group by 1, 2
	),

-- Get historical data for percentile calculation (last year only)
historical_mep as
	(
	 select 
	 	h.pt_sc_date
	 	, h.warehouse
	 	, sc.building_type
	 	, sum(h.mepcount) as mep_count
	 	, sum(h.inductedpackages) as inducted_packages
	 	, case 
	 		when (sum(h.mepcount) + sum(h.inductedpackages)) > 0 then (sum(h.mepcount) * 100.0 / (sum(h.mepcount) + sum(h.inductedpackages)))
	 		else 0
	 	  end as mep_pct
	 from "andes"."ar-performance-n-insights.hourly_robin_metrics_md" h
	 left join (select distinct site, building_type from sc_info) sc
	 	on h.warehouse = sc.site
	 where year(h.pt_sc_date) = year(current_date) - 1
	 group by 1, 2, 3
	),

-- Calculate percentiles by building_type across entire last year
historical_percentiles as
	(
	 select 
	 	building_type
	 	, approx_percentile(mep_pct, 0.50) as p50
	 	, approx_percentile(mep_pct, 0.75) as p75
	 	, approx_percentile(mep_pct, 0.90) as p90
	 	, approx_percentile(mep_pct, 0.95) as p95
	 from historical_mep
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
	, d.mep_count
	, d.inducted_packages
	, d.mep_pct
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
				when d.mep_pct <= p.p50 then 0
				when d.mep_pct <= p.p75 then 1
				when d.mep_pct <= p.p90 then 2.5
				when d.mep_pct <= p.p95 then 4
				else 5
			end
		else 0
	  end as mep_pctile_score
	, 5 as target
	, (d.mep_pct - 5) / 5.0 as pct_diff_from_target
	, case 
		when d.mep_pct <= 5 then 0
		when (d.mep_pct - 5) / 5.0 < 0.10 then 1
		when (d.mep_pct - 5) / 5.0 < 0.25 then 2.5
		when (d.mep_pct - 5) / 5.0 < 0.50 then 4
		else 5
	  end as mep_target_score
	, case 
		-- Air Gateway and Softline: only target score
		when sc.building_type in ('Air Gateway', 'Softline') then
			case 
				when d.mep_pct <= 5 then 0
				when (d.mep_pct - 5) / 5.0 < 0.10 then 1
				when (d.mep_pct - 5) / 5.0 < 0.25 then 2.5
				when (d.mep_pct - 5) / 5.0 < 0.50 then 4
				else 5
			end
		-- Gen11 and Sort Center: pctile_score + target_score
		when sc.building_type in ('Gen11', 'Sort Center') then
			(case 
				when d.mep_pct <= p.p50 then 0
				when d.mep_pct <= p.p75 then 1
				when d.mep_pct <= p.p90 then 2.5
				when d.mep_pct <= p.p95 then 4
				else 5
			end) + (case 
				when d.mep_pct <= 5 then 0
				when (d.mep_pct - 5) / 5.0 < 0.10 then 1
				when (d.mep_pct - 5) / 5.0 < 0.25 then 2.5
				when (d.mep_pct - 5) / 5.0 < 0.50 then 4
				else 5
			end)
		else 0
	  end as mep_total_score
from daily_site_mep d
left join (select distinct site, region, building_type, drive_type from sc_info) sc
	on d.warehouse = sc.site
left join historical_percentiles p
	on sc.building_type = p.building_type
order by d.pt_sc_date desc, d.warehouse
)
-- testing testing testing
select date(pt_sc_date) as report_date,
       warehouse,
       region,
       building_type,
       drive_type,
       'mep_pct' as metric_name,
       'sortation' as solution_type,
       'test' as super_region,
       cast(mep_pct as decimal(38,8)) as metric_value,
       cast(mep_count as decimal(38,8)) as numerator,
       cast((mep_count + inducted_packages) as decimal(38,8)) as denominator,
       cast(target as smallint) as target_value,
       cast(percentile_50th as decimal(38,8)) as bottom_50percentile,
       cast(percentile_75th as decimal(38,8)) as bottom_25percentile,
       cast(percentile_90th as decimal(38,8)) as bottom_10percentile,
       cast(percentile_95th as decimal(38,8)) as bottom_5percentile,
       cast(mep_pctile_score as decimal(38,8)) as percentile_score,
       cast(mep_target_score as decimal(38,8)) as target_score,
       cast(mep_total_score as decimal(38,8)) as metric_total_score,
       cast((year(current_date) - 1) as smallint) as percentile_basis,
       'input' as metric_type,
       'site' as agg_level
from output1
where pt_sc_date < current_date
