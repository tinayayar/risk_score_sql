-- High Priority Fiducial Risk Score
-- Calculates high_priority_fid count for past 90 days at daily and site level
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
	from ar_metadata.zones_v3_prod_v as floor
	join ar_metadata.warehouses_v3_prod_v  as wh
		on floor.warehouse =wh.warehouse
	left join pni_tables.site_go_live_date s on s.site = wh.warehouse
    where
    	zone_status = 'LIVE'
    	and zone_type in ('AGPACKAGESORT', 'AHPACKAGESORT', 'XDPACKAGESORT','GFPACKAGESORT',
    		'SLPACKAGESORT','SORTCENTER', 'DSPACKAGESORT')
  ),

-- Get high priority fiducial data for past 90 days at daily and site level
replacement as
	(
	 select
	 	pt_event_date
	 	, site
	 	, area
	 	, eventguid
	 	, json_extract_scalar(cast(payload as json),'$.priority') as priority
	 	, json_extract_scalar(cast(payload as json),'$.id') as device_id
	 	, json_extract_scalar(cast(payload as json),'$.message') as replacement
	 from ardl_common_prodna.ar_hw_services_alarms_v
	 where json_extract_scalar(cast(device as json),'$.devicetype') = 'FIDUCIAL'
	 	and pt_event_date >= current_date - interval '90' day
	),

daily_site_hi_priority_fid as
	(
	 select
	 	re.pt_event_date as pt_sc_date
	 	, re.site
	 	, 'AMZN'||':'||re.site||':'||re.area as kiva_system_key
	 	, coalesce(hp.high_priority_fid,0) as high_priority_fid
	 	, count(distinct case when replacement like '%has replaced its barcode%' then device_id end) as replacement_count
	 from replacement re
	 left join
	 	(
	 	 select
	 	 	pt_event_date
	 	 	, site
	 	 	, area
	 	 	, count(distinct device_id) as high_priority_fid
	 	 from replacement
	 	 where priority like '%HIGH%'
	 	 group by 1,2,3
	 	) hp
	 on re.pt_event_date = hp.pt_event_date and re.site = hp.site and re.area = hp.area
	 group by 1,2,3,4
	),

-- Get historical data for percentile calculation (last year only)
historical_replacement as
	(
	 select
	 	pt_event_date
	 	, site
	 	, area
	 	, eventguid
	 	, json_extract_scalar(cast(payload as json),'$.priority') as priority
	 	, json_extract_scalar(cast(payload as json),'$.id') as device_id
	 	, json_extract_scalar(cast(payload as json),'$.message') as replacement
	 from ardl_common_prodna.ar_hw_services_alarms_v
	 where json_extract_scalar(cast(device as json),'$.devicetype') = 'FIDUCIAL'
	 	and year(pt_event_date) = year(current_date) - 1
	),

historical_hi_priority_fid as
	(
	 select
	 	re.pt_event_date as pt_sc_date
	 	, re.site
	 	, 'AMZN'||':'||re.site||':'||re.area as kiva_system_key
	 	, sc.building_type
	 	, coalesce(hp.high_priority_fid,0) as high_priority_fid
	 from historical_replacement re
	 join sc_info sc
	 	on 'AMZN'||':'||re.site||':'||re.area = sc.kiva_system_key
	 left join
	 	(
	 	 select
	 	 	pt_event_date
	 	 	, site
	 	 	, area
	 	 	, count(distinct device_id) as high_priority_fid
	 	 from historical_replacement
	 	 where priority like '%HIGH%'
	 	 group by 1,2,3
	 	) hp
	 on re.pt_event_date = hp.pt_event_date and re.site = hp.site and re.area = hp.area
	 group by 1,2,3,4,5
	),

-- Calculate percentiles by building_type across entire last year
historical_percentiles as
	(
	 select 
	 	building_type
	 	, approx_percentile(high_priority_fid, 0.50) as p50
	 	, approx_percentile(high_priority_fid, 0.75) as p75
	 	, approx_percentile(high_priority_fid, 0.90) as p90
	 	, approx_percentile(high_priority_fid, 0.95) as p95
	 from historical_hi_priority_fid
	 where building_type in ('Gen11', 'Sort Center')
	 group by building_type
	),

-- Calculate risk scores based on percentile thresholds and target
output1 as
(
select
	d.pt_sc_date
	, sc.site as warehouse
	, sc.region
	, sc.building_type
	, sc.drive_type
	, d.high_priority_fid
	, d.replacement_count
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
				when d.high_priority_fid <= p.p50 then 0
				when d.high_priority_fid <= p.p75 then 1
				when d.high_priority_fid <= p.p90 then 2.5
				when d.high_priority_fid <= p.p95 then 4
				else 5
			end
		else 0
	  end as hi_priority_fid_pctile_score
	, 50 as target
	, (d.high_priority_fid - 50) / 50.0 as pct_diff_from_target
	, case 
		when d.high_priority_fid <= 50 then 0
		when (d.high_priority_fid - 50) / 50.0 < 0.10 then 1
		when (d.high_priority_fid - 50) / 50.0 < 0.25 then 2.5
		when (d.high_priority_fid - 50) / 50.0 < 0.50 then 4
		else 5
	  end as hi_priority_fid_target_score
	, case 
		-- Air Gateway and Softline: only target score
		when sc.building_type in ('Air Gateway', 'Softline') then
			case 
				when d.high_priority_fid <= 50 then 0
				when (d.high_priority_fid - 50) / 50.0 < 0.10 then 1
				when (d.high_priority_fid - 50) / 50.0 < 0.25 then 2.5
				when (d.high_priority_fid - 50) / 50.0 < 0.50 then 4
				else 5
			end
		-- Gen11 and Sort Center: pctile_score + target_score
		when sc.building_type in ('Gen11', 'Sort Center') then
			(case 
				when d.high_priority_fid <= p.p50 then 0
				when d.high_priority_fid <= p.p75 then 1
				when d.high_priority_fid <= p.p90 then 2.5
				when d.high_priority_fid <= p.p95 then 4
				else 5
			end) + (case 
				when d.high_priority_fid <= 50 then 0
				when (d.high_priority_fid - 50) / 50.0 < 0.10 then 1
				when (d.high_priority_fid - 50) / 50.0 < 0.25 then 2.5
				when (d.high_priority_fid - 50) / 50.0 < 0.50 then 4
				else 5
			end)
		else 0
	  end as hi_priority_fid_total_score
from daily_site_hi_priority_fid d
join sc_info sc
	on d.kiva_system_key = sc.kiva_system_key
left join historical_percentiles p
	on sc.building_type = p.building_type
order by d.pt_sc_date desc, sc.site
)
select date(pt_sc_date) as report_date,
       warehouse,
       region,
       building_type,
       drive_type,
       'high_priority_fid' as metric_name,
       'sortation' as solution_type,
       'test' as super_region,
       cast(high_priority_fid as decimal(38,8)) as metric_value,
       cast(high_priority_fid as decimal(38,8)) as numerator,
       cast(null as decimal(38,8)) as denominator,
       cast(target as smallint) as target_value,
       cast(percentile_50th as decimal(38,8)) as bottom_50percentile,
       cast(percentile_75th as decimal(38,8)) as bottom_25percentile,
       cast(percentile_90th as decimal(38,8)) as bottom_10percentile,
       cast(percentile_95th as decimal(38,8)) as bottom_5percentile,
       cast(hi_priority_fid_pctile_score as decimal(38,8)) as percentile_score,
       cast(hi_priority_fid_target_score as decimal(38,8)) as target_score,
       cast(hi_priority_fid_total_score as decimal(38,8)) as metric_total_score,
       cast((year(current_date) - 1) as smallint) as percentile_basis,
       'input' as metric_type,
       'site' as agg_level
from output1
where pt_sc_date < current_date
--and pt_sc_date = date '2026-03-01' and warehouse = 'SAN5'
--and region != 'NA'
